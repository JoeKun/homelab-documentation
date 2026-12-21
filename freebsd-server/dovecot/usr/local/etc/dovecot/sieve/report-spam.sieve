# /usr/local/etc/dovecot/sieve/report-spam.sieve: learn a message moved into the Spam folder as spam

require [
    "vnd.dovecot.pipe",
    "copy",
    "imapsieve",
    "environment",
    "variables"
];

if environment :matches "imap.user" "*" {
    set "user" "${1}";
}

pipe :copy "train-rspamd" ["spam", "${user}"];
