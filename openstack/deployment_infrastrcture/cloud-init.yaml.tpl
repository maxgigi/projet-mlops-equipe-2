#cloud-config
package_update: true
packages:
  - qemu-guest-agent
  - curl
  - iputils-ping
  - dnsutils
runcmd:
  - systemctl enable --now qemu-guest-agent
ssh_pwauth: true
chpasswd:
  expire: false
#cloud-config
ssh_authorized_keys:
${SSH_KEYS}
