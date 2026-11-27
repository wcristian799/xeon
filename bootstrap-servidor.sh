#!/usr/bin/env bash
# =============================================================================
#  bootstrap-servidor.sh
#  Setup inicial do servidor dual Xeon — Ubuntu Server 26.04 LTS (minimized)
#
#  Feito para o Roberto rodar com UM comando, logo após a instalação:
#    curl -fsSL <URL-deste-arquivo> | sudo bash
#  (ou, com o arquivo local:  sudo bash bootstrap-servidor.sh)
#
#  O que faz, nesta ordem:
#    1. Tailscale PRIMEIRO: mostra link/QR, espera aprovação → acesso remoto ok
#    2. Atualiza o sistema e instala o pacote base (dev, monitoramento, rede)
#    3. Hostname, fuso horário, journald, swap
#    4. SSH endurecido (login só por chave, quando já houver chave instalada)
#    5. Firewall (UFW) + fail2ban + atualizações automáticas de segurança
#    6. Tuning p/ dual socket: tuned, NUMA, irqbalance, sysctl, limites
#    7. Docker
#    8. Ferramentas de dev: Claude Code, uv (Python), Node LTS (nvm), gh, tmux
#
#  Todas as variáveis abaixo são opcionais (passe antes do bash:
#    curl -fsSL <URL> | sudo GH_USER=fulano bash ).
#  Rodar de novo é seguro (idempotente). Log em /var/log/bootstrap-servidor.log
# =============================================================================
set -Eeuo pipefail

# ---------- Configuração (sobrescreva via variáveis de ambiente) -------------
SERVER_HOSTNAME="${SERVER_HOSTNAME:-xeon}"      # nome fixo no Tailscale (MagicDNS): ssh xeon
TARGET_USER="${TARGET_USER:-${SUDO_USER:-}}"     # usuário que vai programar
GH_USER="${GH_USER:-}"                           # importa chaves de github.com/<user>.keys
TS_AUTHKEY="${TS_AUTHKEY:-}"                     # auth key do Tailscale (vazio = login por link/QR)
TS_ADVERTISE_ROUTES="${TS_ADVERTISE_ROUTES:-}"   # ex: 192.168.1.0/24 p/ alcançar LAN/BMC pelo Tailscale
TIMEZONE="${TIMEZONE:-America/Sao_Paulo}"
INSTALL_DOCKER="${INSTALL_DOCKER:-1}"
INSTALL_DEV_TOOLS="${INSTALL_DEV_TOOLS:-1}"      # Claude Code, uv, Node LTS
TUNED_PROFILE="${TUNED_PROFILE:-throughput-performance}"
LAN_SSH_FALLBACK="${LAN_SSH_FALLBACK:-1}"        # SSH pela rede local como plano B
SWAP_SIZE="${SWAP_SIZE:-8G}"                     # só cria se não existir swap
NVM_VERSION="${NVM_VERSION:-v0.40.3}"

LOG=/var/log/bootstrap-servidor.log

# ---------- Helpers ----------------------------------------------------------
log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[1;32m    ok: %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[aviso] %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m[erro] %s\033[0m\n' "$*"; exit 1; }

as_user() { runuser -l "$TARGET_USER" -c "$1" </dev/null; }

# Instala só os pacotes que existem no repositório (não quebra se algum sumir)
apt_install() {
  local available=() p
  for p in "$@"; do
    if apt-cache show "$p" >/dev/null 2>&1; then
      available+=("$p")
    else
      warn "pacote indisponível, pulando: $p"
    fi
  done
  if ((${#available[@]})); then
    apt-get install -y "${available[@]}"
  fi
}

# Escreve arquivo de config (sempre sobrescreve — fonte da verdade é este script)
write_file() { local path="$1"; mkdir -p "$(dirname "$path")"; cat > "$path"; }

lan_ips() { hostname -I | tr ' ' '\n' | grep -Ev '^(100\.|172\.17\.|fd|$)' | paste -sd' ' || true; }

# Todo o trabalho fica dentro de main(): com "curl | sudo bash" o bash lê o
# arquivo inteiro antes de executar, então nenhum comando "come" o resto do script.
main() {
trap 'warn "falhou na linha $LINENO: $BASH_COMMAND"' ERR

# ---------- Pré-checagens ----------------------------------------------------
[[ $EUID -eq 0 ]] || die "rode com sudo (ex.: curl -fsSL <URL> | sudo bash)"
# shellcheck disable=SC1091
. /etc/os-release
[[ "${ID:-}" == ubuntu ]] || die "feito para Ubuntu (detectado: ${ID:-?})"
[[ "${VERSION_ID:-}" == "26.04" ]] || warn "feito para 26.04; detectado ${VERSION_ID:-?}. Seguindo mesmo assim."
[[ -n "$TARGET_USER" && "$TARGET_USER" != root ]] || die "rode logado com o seu usuário (não root), usando sudo"
id "$TARGET_USER" >/dev/null 2>&1 || die "usuário '$TARGET_USER' não existe"
TARGET_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"

exec </dev/null
touch "$LOG"; chmod 600 "$LOG"
exec > >(tee -a "$LOG") 2>&1
echo "===== bootstrap iniciado em $(date -Is) ====="

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

# =============================================================================
log "1/8 Acesso remoto (Tailscale)"
# =============================================================================
if ! command -v tailscale >/dev/null 2>&1; then
  curl -fsSL https://tailscale.com/install.sh | sh
fi
systemctl enable --now tailscaled

if [[ -n "$TS_ADVERTISE_ROUTES" ]]; then
  write_file /etc/sysctl.d/95-tailscale-forward.conf <<'EOF'
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
EOF
  sysctl -p /etc/sysctl.d/95-tailscale-forward.conf >/dev/null
fi

if tailscale ip -4 >/dev/null 2>&1; then
  ok "Tailscale já conectado"
  if [[ -n "$SERVER_HOSTNAME" ]]; then
    tailscale set --hostname="$SERVER_HOSTNAME" || true
  fi
  if [[ -n "$TS_ADVERTISE_ROUTES" ]]; then
    tailscale set --advertise-routes="$TS_ADVERTISE_ROUTES"
  fi
else
  TS_ARGS=(--hostname="${SERVER_HOSTNAME:-$(hostname)}")
  [[ -n "$TS_ADVERTISE_ROUTES" ]] && TS_ARGS+=(--advertise-routes="$TS_ADVERTISE_ROUTES")
  if [[ -n "$TS_AUTHKEY" ]]; then
    tailscale up --authkey="$TS_AUTHKEY" "${TS_ARGS[@]}"
  else
    cat <<'EOF'

  ###################################################################
  #  ROBERTO: aponte a câmera do celular para o QR code abaixo e     #
  #  mande o LINK pelo WhatsApp. NÃO abra o link você mesmo.         #
  #  A instalação continua sozinha quando o link for aprovado.       #
  ###################################################################

EOF
    tailscale up --qr "${TS_ARGS[@]}"
  fi
fi
tailscale set --auto-update >/dev/null 2>&1 || true
TS_IP="$(tailscale ip -4 2>/dev/null | head -n1 || true)"

cat <<EOF

  ###################################################################
     ACESSO REMOTO OK  —  nome fixo: ${SERVER_HOSTNAME:-$(hostname)}
     IP Tailscale: ${TS_IP:-?}
     IP local:     $(lan_ips)

     Roberto: não precisa mandar nada. O resto continua sozinho
     (uns 10-15 min). Pode deixar rodando.
  ###################################################################

EOF

# =============================================================================
log "2/8 Atualizando sistema e instalando pacotes base"
# =============================================================================
apt-get update
apt-get -y -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold full-upgrade

apt_install \
  ca-certificates curl wget gnupg lsb-release software-properties-common \
  vim nano less man-db bash-completion tmux mosh \
  git git-lfs gh jq unzip zip xz-utils rsync tree ripgrep fd-find fzf ncdu \
  lsof strace file dnsutils iputils-ping traceroute netcat-openbsd iperf3 ethtool \
  build-essential pkg-config cmake python3 python3-venv python3-pip python3-dev \
  htop btop iotop sysstat nload iftop lm-sensors smartmontools nvme-cli ipmitool \
  hwloc numactl intel-microcode irqbalance tuned \
  linux-tools-common linux-tools-generic "linux-tools-$(uname -r)" \
  openssh-server ssh-import-id ufw fail2ban python3-systemd unattended-upgrades

ok "pacotes instalados"

# =============================================================================
log "3/8 Hostname, fuso, journald, swap"
# =============================================================================
timedatectl set-timezone "$TIMEZONE"
ok "fuso: $TIMEZONE"

if [[ -n "$SERVER_HOSTNAME" ]]; then
  hostnamectl set-hostname "$SERVER_HOSTNAME"
  if grep -q '^127\.0\.1\.1' /etc/hosts; then
    sed -i "s/^127\.0\.1\.1.*/127.0.1.1\t$SERVER_HOSTNAME/" /etc/hosts
  else
    printf '127.0.1.1\t%s\n' "$SERVER_HOSTNAME" >> /etc/hosts
  fi
  # impede o cloud-init de reverter o hostname no próximo boot
  if [[ -d /etc/cloud/cloud.cfg.d ]]; then
    echo 'preserve_hostname: true' > /etc/cloud/cloud.cfg.d/99-preserve-hostname.cfg
  fi
  tailscale set --hostname="$SERVER_HOSTNAME" >/dev/null 2>&1 || true
  ok "hostname: $SERVER_HOSTNAME"
fi

write_file /etc/systemd/journald.conf.d/90-servidor.conf <<'EOF'
[Journal]
Storage=persistent
SystemMaxUse=2G
EOF
systemctl restart systemd-journald

if [[ -z "$(swapon --show --noheadings)" ]]; then
  ROOT_FS="$(findmnt -no FSTYPE /)"
  if [[ "$ROOT_FS" == ext4 || "$ROOT_FS" == xfs ]]; then
    fallocate -l "$SWAP_SIZE" /swap.img
    chmod 600 /swap.img
    mkswap /swap.img >/dev/null
    swapon /swap.img
    grep -q '^/swap.img' /etc/fstab || echo '/swap.img none swap sw 0 0' >> /etc/fstab
    ok "swap de $SWAP_SIZE criado"
  else
    warn "sem swap e / é $ROOT_FS — crie swap manualmente se quiser"
  fi
else
  ok "swap já existe"
fi

systemctl enable --now fstrim.timer >/dev/null 2>&1 || true
sed -i 's/^ENABLED="false"/ENABLED="true"/' /etc/default/sysstat 2>/dev/null || true
systemctl enable --now sysstat >/dev/null 2>&1 || true

# =============================================================================
log "4/8 SSH"
# =============================================================================
if [[ -n "$GH_USER" ]]; then
  if as_user "ssh-import-id gh:$GH_USER"; then
    ok "chaves importadas de github.com/$GH_USER"
  else
    warn "não consegui importar chaves do GitHub ($GH_USER)"
  fi
fi

AUTH_KEYS="$TARGET_HOME/.ssh/authorized_keys"
HAS_KEYS=0
if [[ -s "$AUTH_KEYS" ]] && grep -qE '^(ssh-(ed25519|rsa)|ecdsa-|sk-)' "$AUTH_KEYS"; then
  HAS_KEYS=1
fi

if ((HAS_KEYS)); then
  PASS_AUTH=no
  ok "chave SSH encontrada — login por senha via SSH será DESLIGADO"
else
  PASS_AUTH=yes
  warn "nenhuma chave em $AUTH_KEYS — mantendo senha via SSH LIGADA (rode de novo depois de adicionar a chave)"
fi

# 10- vem antes do 50-cloud-init.conf → nossas opções têm prioridade
write_file /etc/ssh/sshd_config.d/10-servidor.conf <<EOF
# gerado por bootstrap-servidor.sh
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication $PASS_AUTH
KbdInteractiveAuthentication no
MaxAuthTries 4
LoginGraceTime 30
X11Forwarding no
AllowTcpForwarding yes
AllowAgentForwarding yes
ClientAliveInterval 60
ClientAliveCountMax 10
MaxSessions 30
MaxStartups 30:30:100
AcceptEnv LANG LC_* COLORTERM TERM_PROGRAM
EOF

mkdir -p /run/sshd
sshd -t || die "config do sshd inválida — nada foi reiniciado"
systemctl enable ssh.socket >/dev/null 2>&1 || systemctl enable ssh.service >/dev/null 2>&1 || true
systemctl try-reload-or-restart ssh.service || true
ok "sshd configurado"

# =============================================================================
log "5/8 Firewall, fail2ban, atualizações automáticas"
# =============================================================================
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow in on tailscale0 comment 'tudo via Tailscale' >/dev/null
ufw allow 41641/udp comment 'tailscale conexao direta' >/dev/null
if ((LAN_SSH_FALLBACK)); then
  for net in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16; do
    ufw allow from "$net" to any port 22 proto tcp comment 'ssh LAN (plano B)' >/dev/null
  done
fi
ufw --force enable >/dev/null
if ((LAN_SSH_FALLBACK)); then
  ok "UFW ativo: entrada via Tailscale + SSH da rede local"
else
  ok "UFW ativo: entrada só via Tailscale"
fi

write_file /etc/fail2ban/jail.d/90-servidor.conf <<'EOF'
[sshd]
enabled  = true
backend  = systemd
maxretry = 5
findtime = 10m
bantime  = 1h
ignoreip = 127.0.0.1/8 ::1 100.64.0.0/10
EOF
systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban || warn "fail2ban não subiu — veja: journalctl -u fail2ban"

write_file /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF
write_file /etc/apt/apt.conf.d/52unattended-servidor <<'EOF'
// Nunca reiniciar sozinho: servidor remoto, reboot é decisão humana.
Unattended-Upgrade::Automatic-Reboot "false";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF
ok "atualizações de segurança automáticas (sem reboot automático)"

# =============================================================================
log "6/8 Desempenho (dual Xeon / NUMA / 128 GB)"
# =============================================================================
systemctl enable --now irqbalance >/dev/null 2>&1 || true

if command -v tuned-adm >/dev/null 2>&1; then
  systemctl enable --now tuned >/dev/null 2>&1 || true
  tuned-adm profile "$TUNED_PROFILE" && ok "tuned: $TUNED_PROFILE"
elif command -v cpupower >/dev/null 2>&1; then
  cpupower frequency-set -g performance >/dev/null && ok "governor: performance"
else
  warn "nem tuned nem cpupower disponíveis — governor não ajustado"
fi

echo tcp_bbr > /etc/modules-load.d/bbr.conf
modprobe tcp_bbr 2>/dev/null || true

write_file /etc/sysctl.d/90-servidor.conf <<'EOF'
# gerado por bootstrap-servidor.sh
# --- Dev: watchers de arquivo (VS Code, Node, Vite, webpack, Claude Code) ---
fs.inotify.max_user_watches   = 2097152
fs.inotify.max_user_instances = 8192
vm.max_map_count              = 1048576

# --- Memória (128 GB): flush de páginas sujas em lotes menores, swap só em último caso ---
vm.swappiness              = 10
vm.dirty_background_bytes  = 536870912
vm.dirty_bytes             = 2147483648

# --- NUMA: kernel migra páginas p/ perto da CPU que usa ---
kernel.numa_balancing = 1

# --- Rede: BBR (melhor p/ acesso remoto), buffers maiores ---
net.core.default_qdisc          = fq
net.ipv4.tcp_congestion_control = bbr
net.core.somaxconn              = 8192
net.core.netdev_max_backlog     = 16384
net.ipv4.tcp_fastopen           = 3
net.core.rmem_max               = 67108864
net.core.wmem_max               = 67108864
net.ipv4.tcp_rmem               = 4096 131072 67108864
net.ipv4.tcp_wmem               = 4096 65536 67108864
EOF
sysctl --system >/dev/null || warn "algum sysctl não aplicou — veja: sysctl --system"

write_file /etc/security/limits.d/90-servidor.conf <<'EOF'
*    soft nofile 65536
*    hard nofile 1048576
root soft nofile 65536
root hard nofile 1048576
EOF
write_file /etc/systemd/system.conf.d/90-limits.conf <<'EOF'
[Manager]
DefaultLimitNOFILE=65536:1048576
EOF
write_file /etc/systemd/user.conf.d/90-limits.conf <<'EOF'
[Manager]
DefaultLimitNOFILE=65536:1048576
EOF
systemctl daemon-reexec || true
sensors-detect --auto >/dev/null 2>&1 || true
ok "sysctl, limites e sensores configurados"

# =============================================================================
log "7/8 Docker"
# =============================================================================
if ((INSTALL_DOCKER)); then
  if ! command -v docker >/dev/null 2>&1; then
    install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
    chmod a+r /etc/apt/keyrings/docker.asc
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${VERSION_CODENAME} stable" \
      > /etc/apt/sources.list.d/docker.list
    if apt-get update && apt-cache show docker-ce >/dev/null 2>&1; then
      apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      ok "Docker CE (repo oficial)"
    else
      warn "repo da Docker ainda sem '${VERSION_CODENAME}' — usando pacote do Ubuntu"
      rm -f /etc/apt/sources.list.d/docker.list
      apt-get update
      apt_install docker.io docker-compose-v2 docker-buildx
    fi
  fi
  if [[ ! -f /etc/docker/daemon.json ]]; then
    write_file /etc/docker/daemon.json <<'EOF'
{
  "log-driver": "local",
  "log-opts": { "max-size": "50m", "max-file": "3" },
  "live-restore": true,
  "default-ulimits": { "nofile": { "Name": "nofile", "Soft": 65536, "Hard": 1048576 } }
}
EOF
  fi
  systemctl enable --now docker >/dev/null 2>&1 || true
  systemctl restart docker || warn "docker não reiniciou — veja: journalctl -u docker"
  usermod -aG docker "$TARGET_USER"
  ok "Docker pronto ($TARGET_USER no grupo docker — vale após novo login)"
else
  ok "Docker pulado (INSTALL_DOCKER=0)"
fi

# =============================================================================
log "8/8 Ferramentas de dev para $TARGET_USER"
# =============================================================================
as_user "mkdir -p ~/projetos ~/.local/bin"

if [[ ! -f "$TARGET_HOME/.tmux.conf" ]]; then
  write_file "$TARGET_HOME/.tmux.conf" <<'EOF'
set -g mouse on
set -g history-limit 100000
set -g default-terminal "tmux-256color"
set -ga terminal-overrides ",xterm-256color:RGB"
set -sg escape-time 10
set -g base-index 1
setw -g pane-base-index 1
set -g renumber-windows on
set -g set-clipboard on
EOF
  chown "$TARGET_USER:" "$TARGET_HOME/.tmux.conf"
fi

# atalho: fdfind -> fd
if [[ -x /usr/bin/fdfind && ! -e "$TARGET_HOME/.local/bin/fd" ]]; then
  as_user "ln -s /usr/bin/fdfind ~/.local/bin/fd"
fi

if ((INSTALL_DEV_TOOLS)); then
  if [[ ! -x "$TARGET_HOME/.local/bin/claude" ]]; then
    if as_user "curl -fsSL https://claude.ai/install.sh | bash"; then
      ok "Claude Code instalado"
    else
      warn "falha ao instalar Claude Code"
    fi
  else
    ok "Claude Code já instalado"
  fi

  if [[ ! -x "$TARGET_HOME/.local/bin/uv" ]]; then
    if as_user "curl -LsSf https://astral.sh/uv/install.sh | sh"; then
      ok "uv instalado"
    else
      warn "falha ao instalar uv"
    fi
  fi

  if [[ ! -d "$TARGET_HOME/.nvm" ]]; then
    as_user "curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/${NVM_VERSION}/install.sh | bash" \
      || warn "falha ao instalar nvm"
  fi
  if as_user 'export NVM_DIR="$HOME/.nvm"; . "$NVM_DIR/nvm.sh" && nvm install --lts >/dev/null && nvm alias default "lts/*" >/dev/null'; then
    ok "Node LTS via nvm"
  else
    warn "falha ao instalar Node LTS"
  fi
fi

# =============================================================================
#  Resumo
# =============================================================================
BMC_IP=""
if modprobe ipmi_si 2>/dev/null && modprobe ipmi_devintf 2>/dev/null; then
  BMC_IP="$(ipmitool lan print 1 2>/dev/null | awk -F': *' '/^IP Address  /{print $2}' || true)"
fi

CPU_MODEL="$(lscpu | awk -F': *' '/Model name/{print $2; exit}')"
SOCKETS="$(lscpu | awk -F': *' '/Socket\(s\)/{print $2; exit}')"
THREADS="$(nproc)"
NUMA_NODES="$(lscpu | awk -F': *' '/NUMA node\(s\)/{print $2; exit}')"
MEM="$(free -h | awk '/^Mem:/{print $2}')"

cat <<EOF

=====================================================================
 SERVIDOR PRONTO — $(hostname)
=====================================================================
 CPU ............ $CPU_MODEL
 Sockets/threads  $SOCKETS sockets, $THREADS threads, $NUMA_NODES nós NUMA
 RAM ............ $MEM
 IP LAN ......... $(lan_ips)
 IP Tailscale ... ${TS_IP:-?}   (MagicDNS: $(hostname))
 BMC/IPMI ....... ${BMC_IP:-não detectado}
 tuned .......... $(tuned-adm active 2>/dev/null | sed 's/.*: //' || echo '-')
 SSH por senha .. $PASS_AUTH
 Log ............ $LOG
---------------------------------------------------------------------
 Roberto: terminou! Digite  exit  e pode desligar o monitor.

 Admin (remoto):
   1. ssh $TARGET_USER@$(hostname)  →  sudo reboot   (kernel/microcode novos)
   2. tmux new -As dev   →   claude   (faça /login)
   3. Painel do Tailscale: desative "Key expiry" desta máquina
EOF
if ((HAS_KEYS == 0)); then
  echo "   !! Sem chave SSH: adicione a sua e rode o script de novo para desligar senha."
fi
echo "====================================================================="
}

main "$@"
