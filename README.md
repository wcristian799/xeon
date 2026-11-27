# xeon

Setup inicial do servidor de desenvolvimento (Ubuntu Server 26.04 LTS).

Logo após instalar o Ubuntu, no próprio servidor:

```bash
curl -fsSL https://raw.githubusercontent.com/wcristian799/xeon/main/bootstrap-servidor.sh | sudo bash
```

O script liga o Tailscale primeiro (mostra um QR code para aprovar) e depois instala e configura o resto sozinho. Log em `/var/log/bootstrap-servidor.log`.
