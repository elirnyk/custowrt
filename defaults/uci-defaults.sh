cat <<'END' > /lib/preinit/81_persistent_interfaces
#!/bin/sh
RENAME_FILE=/tmp/persistent_renames
rm -f $RENAME_FILE
touch $RENAME_FILE

for i in $(ls /sys/class/net/*/device/uevent 2>/dev/null | awk -F'/' '{print $5}'); do
  TARGET=""
  PCISLOT=$(grep ^PCI_SLOT_NAME /sys/class/net/$i/device/uevent 2>/dev/null | awk -F'=' '{print $2}')
  if [ -n "$PCISLOT" ]; then
    TARGET=$(awk -v slot="$PCISLOT" '$1 == slot {print $2; exit}' /etc/persistent-interfaces)
  fi
  if [ -z "$TARGET" ]; then
    MAC=$(cat /sys/class/net/$i/address | tr 'A-F' 'a-f')
    TARGET=$(awk -v mac="$MAC" 'tolower($1) == mac {print $2; exit}' /etc/persistent-interfaces)
  fi
  if [ -n "$TARGET" ] && [ "$i" != "$TARGET" ]; then
    echo "${i}|${TARGET}" >> $RENAME_FILE
  fi
done

NUM=$(wc -l < $RENAME_FILE)
if [ "$NUM" -eq 0 ]; then
  echo "PERSISTENT INTERFACES: No interfaces to rename"
  rm -f $RENAME_FILE
else
  echo "PERSISTENT INTERFACES: $NUM interfaces to rename"
  N=0
  while read -r LINE; do
    OLD=$(echo "$LINE" | cut -d'|' -f1)
    echo "pass1: $OLD -> _tmp${N}"
    ip link set "$OLD" down
    ip link set "$OLD" name "_tmp${N}"
    N=$((N + 1))
  done < $RENAME_FILE

  N=0
  while read -r LINE; do
    NEW=$(echo "$LINE" | cut -d'|' -f2)
    echo "pass2: _tmp${N} -> $NEW"
    ip link set "_tmp${N}" name "$NEW"
    ip link set "$NEW" up
    N=$((N + 1))
  done < $RENAME_FILE

  rm -f $RENAME_FILE
fi
END
touch /etc/persistent-interfaces

uci set network.lan.ipaddr=192.168.192.1

uci set network.wan=interface
uci set network.wan.proto=dhcp
uci set network.wan.device=eth1

uci set network.mgmt=interface
uci set network.mgmt.proto=dhcp
uci set network.mgmt.device=eth127

uci add firewall zone
uci set firewall.@zone[2].name='mgmt'
uci set firewall.@zone[2].network='mgmt'
uci set firewall.@zone[2].input='ACCEPT'
uci set firewall.@zone[2].output='ACCEPT'
uci set firewall.@zone[2].forward='REJECT'

uci commit

echo ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDJCDyhh6u0wdhxpf4E1ngPc/X0inl8vapw7fVZF+NJ3rC3bUff/ZB8qt3Y3vxzogtxe4oMXBylvu20IX5iKzPUPwe+tO/C7hZJY/GvEbLvwD+qA/kKRTX0i9wdmFHf7rH8+uq7wqYEEomUbT5wxNBcryJ18sfUX3uK5QPaZMN5O5xxT1sUlaxqf7BS5bIBaI5hQsNISxv8VnirNkxAjBmVwkedtuz+fdLn1uaVxi/h+JdRtVOK8QTkGh3s6s4DAII0mT0heMdpleppIn989ic/K1H/yfBy9hhSI3truuMm9jnHWFdcH5pT6YoY+kguez+tLiayhQW6GqUd2+Vt7Tv9 ansible@kilowuha > /etc/dropbear/authorized_keys

/etc/init.d/dropbear restart
