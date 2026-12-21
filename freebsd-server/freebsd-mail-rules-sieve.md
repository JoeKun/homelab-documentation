# Server-side mail rules with Sieve on FreeBSD

Most mail clients can sort incoming mail with rules, but those rules only run on the device where they’re defined, and only while that client is running. Rules kept on the mail server instead apply to every message as it’s delivered, whichever client later reads it.

This guide covers a way to set this up with [Pigeonhole](https://pigeonhole.dovecot.org), which adds the [Sieve](https://datatracker.ietf.org/doc/html/rfc5228) mail filtering language to Dovecot, along with ManageSieve, the protocol mail clients and webmail use to upload rules to the server.

This is the seventh step of a multipart mail server setup series.

## Prerequisites

 - Dovecot on `my_server`, with mailboxes for the people in your LDAP directory, following [Mailboxes with Dovecot on FreeBSD](freebsd-mailboxes-dovecot.md).
 - Postfix on `my_server`, delivering mail to Dovecot and forwarding it, following [Receiving and submitting mail with Postfix on FreeBSD](freebsd-receiving-and-submitting-mail-postfix.md) and [Forwarding mail to external addresses with PostSRSd on FreeBSD](freebsd-mail-forwarding-postsrsd.md).


## General approach for mail rules

**One set of rules per user.** Each user can upload several scripts of rules, but only one of them is active at a time. Their scripts live in their own mailbox directory, next to their mail.

**Rules run at delivery.** Dovecot runs the active script when Postfix hands it a message over LMTP, so a rule can file the message into a folder, flag it, or send it on to another address.

**ManageSieve stays on the server.** Dovecot listens on port 4190 for ManageSieve, but that port stays closed in the firewall. Most desktop and mobile mail clients can’t manage server-side rules anyway. Several webmail applications can, but a webmail runs on the server itself.

**Redirected mail is sent from the user’s own address.** A rule that sends a message on to another address is the user’s own choice, so if that address bounces the message, the bounce goes back to the user, who can fix the rule, rather than to the original sender, who can’t.


## Install Pigeonhole

If you’re using `poudriere` following [this guide](freebsd-poudriere.md), then add Pigeonhole to the list of packages built by `poudriere`, along with `sieve-connect`, a command-line ManageSieve client used to test the setup below. Pigeonhole’s default options already include ManageSieve.

```console
# cat << EOF >> /usr/local/etc/poudriere.d/pkglist
mail/dovecot24-pigeonhole
mail/sieve-connect
EOF
```

And build your packages again.

```console
# poudriere bulk \
    -j my_poudriere-arm64-15-2 \
    -p 2026Q4 \
    -f /usr/local/etc/poudriere.d/pkglist
```

Finally, on `my_server`, install the packages.

```console
# pkg install dovecot24-pigeonhole sieve-connect
```


## Configure Dovecot

Sieve is set up in a small [configuration fragment](dovecot/usr/local/etc/dovecot/conf.d/20-sieve.conf), which `dovecot.conf` includes from its `conf.d` directory.

```console
# cd /usr/local/etc/dovecot/conf.d
# ln -s ../../../../../homelab-documentation/freebsd-server/dovecot/usr/local/etc/dovecot/conf.d/20-sieve.conf
```

Here are some of the important parts of this fragment.

ManageSieve is added to the protocols from `dovecot.conf`, and the active script runs whenever Postfix delivers a message over LMTP.

```ini
protocols {
    sieve = yes
}

protocol lmtp {
    mail_plugins {
        sieve = yes
    }
}
```

Each user’s scripts live under `~/sieve`, in their mailbox directory, and `~/.dovecot.sieve` is a symbolic link to the active one.

```ini
sieve_script personal {
    path = ~/sieve
    active_path = ~/.dovecot.sieve
}
```

Redirected mail is sent from the address it was delivered to, such as `amy@my_domain.tld`, even for mail sent to one of the user’s aliases. Bounces then reach the user, and never the original sender. That also keeps the user’s choice of destination private.

```ini
sieve_redirect_envelope_from = recipient
```


## Restart Dovecot

Check the configuration first; the following command prints nothing if the configuration is valid.

```console
# doveconf -n > /dev/null
```

Then restart the `dovecot` service, so that it starts listening for ManageSieve.

```console
# service dovecot restart
```

Dovecot should now listen on port 4190 too.

```console
# sockstat -4 -l -p 4190
USER COMMAND      PID FD PROTO LOCAL ADDRESS         FOREIGN ADDRESS
root dovecot    49403 40 tcp4  *:4190                *:*
```


## Confirm correct behavior

### Upload a rule over ManageSieve

On `my_server`, write a script that files any message whose subject starts with `[homelab]` into a folder of its own, creating that folder if needed.

```console
% cat << EOF > homelab.sieve
require ["fileinto", "mailbox"];

if header :matches "subject" "[homelab]*" {
    fileinto :create "Homelab";
}
EOF
```

Upload it as one of the users from [the LDAP guide](freebsd-ldap.md), such as `amy@my_domain.tld`. `sieve-connect` connects to Dovecot on the same machine, but checks its certificate against the name your mail clients use, then asks for the password.

```console
% sieve-connect --server localhost --tlshostname mail.my_domain.tld \
                --user amy@my_domain.tld                            \
                --localsieve homelab.sieve --remotesieve homelab    \
                --upload
```

Then make it the active script.

```console
% sieve-connect --server localhost --tlshostname mail.my_domain.tld \
                --user amy@my_domain.tld                            \
                --remotesieve homelab --activate
```

Apart from the password prompt, neither command prints anything when it succeeds. Listing Amy’s scripts confirms both: the one you uploaded is there, marked as active.

```console
% sieve-connect --server localhost --tlshostname mail.my_domain.tld \
                --user amy@my_domain.tld --list
```

You should see output similar to this.

```
"homelab" ACTIVE
```

### A message is filed into its folder

From an external account, such as `john@external-domain.tld`, send Amy a message whose subject starts with `[homelab]`, such as `[homelab] Sieve test`.

In `/var/log/maillog`, Dovecot logs the rule filing the message, and Postfix then logs the delivery.

```
dovecot[49588]: lmtp(amy@my_domain.tld)<53828><cIObHVymKGtE0gAAcxECVg>: sieve: msgid=<A5F1A9DD-2A40-428C-A379-F1D5F473D70B@external-domain.tld>: fileinto action: stored mail into mailbox 'Homelab'
[…]
postfix/lmtp[53634]: 6C7F0A4B: to=<amy@my_domain.tld>, relay=my_server.my_domain.tld[private/dovecot-lmtp], delay=0.12, delays=0.05/0.01/0.03/0.02, tls=none, dsn=2.0.0, status=sent (250 2.0.0 <amy@my_domain.tld> cIObHVymKGtE0gAAcxECVg Saved)
```

It now sits in the new `Homelab` folder, rather than in the inbox.

```console
# doveadm search -u amy@my_domain.tld mailbox Homelab subject Sieve
885fe61d5ca6286b44d2000073110256 1
```

### A redirected message is delivered

Write a second script, which sends a copy of any message whose subject starts with `[redirect]` on to an external address, such as `john@external-domain.tld`.

```console
% cat << EOF > redirect.sieve
require "copy";

if header :matches "subject" "[redirect]*" {
    redirect :copy "john@external-domain.tld";
}
EOF
```

Upload it and make it the active script, as above.

```console
% sieve-connect --server localhost --tlshostname mail.my_domain.tld \
                --user amy@my_domain.tld                            \
                --localsieve redirect.sieve --remotesieve redirect  \
                --upload
% sieve-connect --server localhost --tlshostname mail.my_domain.tld \
                --user amy@my_domain.tld                            \
                --remotesieve redirect --activate
```

From an external account, such as `bob@another-domain.tld`, send Amy a message whose subject starts with `[redirect]`. In `/var/log/maillog`, Dovecot logs the rule redirecting the message, and keeping Amy’s copy in her inbox. Postfix then picks up a new message from Amy’s address, and sends it through the mail relay.

```
dovecot[49588]: lmtp(amy@my_domain.tld)<25394><p4o0L5u3KGsyYwAAcxECVg>: sieve: msgid=<3E00B4ED-E1BA-406F-919E-6D56A7C2BFE9@another-domain.tld>: redirect action: forwarded to <john@external-domain.tld>
dovecot[49588]: lmtp(amy@my_domain.tld)<25394><p4o0L5u3KGsyYwAAcxECVg>: sieve: msgid=<3E00B4ED-E1BA-406F-919E-6D56A7C2BFE9@another-domain.tld>: stored mail into mailbox 'INBOX'
[…]
postfix/pickup[74962]: CE8CA92A: uid=517 from=<amy@my_domain.tld>
[…]
postfix/smtp[26675]: CE8CA92A: to=<john@external-domain.tld>, relay=mail-relay.my_domain.tld[45.123.89.67]:465, delay=0.62, delays=0.02/0.02/0.49/0.08, tls=secure, dsn=2.0.0, status=sent (250 2.0.0 Ok: queued as 62644BAC)
```

In the headers of the message John receives, the `Return-Path` is Amy’s address, and SPF passes for it. DMARC passes too, through Bob’s DKIM signature, which the redirect leaves intact.

```
Return-Path: <amy@my_domain.tld>
[…]
Authentication-Results: mx.google.com;
       dkim=pass header.i=@another-domain.tld header.s=selector1 header.b=AbCdEfGh;
       spf=pass (google.com: domain of amy@my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom=amy@my_domain.tld;
       dmarc=pass (p=QUARANTINE sp=REJECT dis=NONE) header.from=another-domain.tld
[…]
X-Sieve-Redirected-From: amy@my_domain.tld
[…]
From: Bob <bob@another-domain.tld>
```

### Remove the test scripts

The server refuses to delete the active script, so deactivate it first, then delete both scripts.

```console
% sieve-connect --server localhost --tlshostname mail.my_domain.tld \
                --user amy@my_domain.tld --deactivate
% sieve-connect --server localhost --tlshostname mail.my_domain.tld \
                --user amy@my_domain.tld --remotesieve redirect     \
                --delete
% sieve-connect --server localhost --tlshostname mail.my_domain.tld \
                --user amy@my_domain.tld --remotesieve homelab      \
                --delete
% rm -f homelab.sieve redirect.sieve
```

Listing Amy’s scripts again should then print nothing.

And with that, the users with a mailbox on your server can keep their own mail rules there.