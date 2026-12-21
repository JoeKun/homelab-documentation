# /usr/local/etc/rspamd/local.d/worker-controller.inc: the web UI, and learning

# The web UI, for nginx on this machine to proxy.
bind_socket = "127.0.0.1:11334";

# Learning from messages users move in or out of their Spam folder, reported
# by Dovecot as its virtual_mail account.
# The socket belongs to that account’s own group: adding the account to the
# rspamd group isn’t enough, since Dovecot ignores its other groups.
bind_socket = "/var/run/rspamd/controller.sock mode=0660 owner=rspamd group=virtual_mail";

# The password for the web UI, hashed with rspamadm pw, and kept out
# of the repository in rspamd.env; see rc.conf.d/rspamd.
password = "{= env.CONTROLLER_PASSWORD_HASH | mandatory('Set RSPAMD_CONTROLLER_PASSWORD_HASH in rspamd.env') =}";
