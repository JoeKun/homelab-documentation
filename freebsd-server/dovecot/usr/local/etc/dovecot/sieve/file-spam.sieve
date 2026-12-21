# /usr/local/etc/dovecot/sieve/file-spam.sieve: file mail marked as spam into the Spam folder

require "fileinto";

# rspamd adds this header to mail scoring above its add header threshold.
if header :is "X-Spam" "Yes" {
    fileinto "Spam";
}
