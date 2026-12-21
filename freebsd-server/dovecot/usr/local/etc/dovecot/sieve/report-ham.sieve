# /usr/local/etc/dovecot/sieve/report-ham.sieve: learn a message moved out of the Spam folder as ham

require [
    "vnd.dovecot.pipe",
    "copy",
    "imapsieve",
    "environment",
    "variables"
];

# Deleting spam isn’t a sign that it was ham.
if environment :is "imap.mailbox" "Trash" {
    stop;
}

if environment :matches "imap.user" "*" {
    set "user" "${1}";
}

pipe :copy "train-rspamd" ["ham", "${user}"];
