# /usr/local/etc/rspamd/local.d/worker-proxy.inc: the milter Postfix talks to

# Postfix hands every message to this socket; members of the rspamd group,
# such as postfix, can connect to it.
bind_socket = "/var/run/rspamd/milter.sock mode=0660 owner=rspamd group=rspamd";

# Scan in this worker itself, which is enough for a small server.
upstream "local" {
    self_scan = yes;
}
