# Receiving and submitting mail with Postfix on FreeBSD

Once you have a basic Dovecot setup for local mailboxes, a natural next step for your mail server setup is to update your configuration to receive mail from the internet for your domains, and to let users with a mailbox send mail from their mail clients. This guide extends an existing Postfix setup to do both, using an LDAP directory to keep track of domain names and users.

This is the fourth step of a multipart mail server setup series.

## Prerequisites

 - Postfix on `my_server`, sending its mail through `my_vps`, following [System mail with Postfix on FreeBSD](freebsd-system-mail-postfix.md) and [Outbound mail relay with Postfix on FreeBSD](freebsd-mail-relay-postfix.md).
 - Dovecot on `my_server`, following [Mailboxes with Dovecot on FreeBSD](freebsd-mailboxes-dovecot.md).
 - Your domains and the people in them in the LDAP directory, following [LDAP directory services with OpenLDAP on FreeBSD](freebsd-ldap.md), such as `amy@my_domain.tld`, who has a mailbox.
 - Authoritative DNS for your domains, following [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md).


## General approach for receiving and submitting mail

**`my_server` is the mail exchanger for your domains.** Other mail servers deliver to it on port 25, since internet service providers usually only block port 25 for *outbound* connections.

**The LDAP directory decides where mail goes.** For each incoming message, Postfix asks the directory whether the domain and the address exist, and which mailbox the address belongs to. Mail for a local mailbox is handed over to Dovecot.

**Mail clients submit on dedicated ports.** Port 25 never offers the ability to log in. Instead, people send mail on port 587, with StartTLS, or on port 465, with implicit TLS, after logging in with the same address and password as for IMAP. Password verification is delegated to Dovecot.

**Outbound mail still leaves through `my_vps`.** Nothing changes on the mail relay, apart from its list of allowed senders for each new domain your users send from.

**Focus on supporting users with a local mailbox.** This guide only covers addresses with a local mailbox, along with their aliases. Alias-only domains, whose addresses all redirect externally, as well as entries whose mail redirects to an external address, are refused as unknown addresses for now. Email forwarding is covered in the next guide in this multipart series.


## DNS records for receiving and submitting mail

Make these changes first, so they have time to propagate while you set up the rest.

**Mail exchange records.** The zone file for `my_domain.tld` already sends its mail to `mx0`, as shown in [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md#mail-exchange-records). Every other domain with mailboxes needs the same `MX` record in its own zone file.

```
@                       IN      MX      10      mx0.my_domain.tld.
```

You may use `mx0.my_domain.tld.` for other domains, like `my_other_domain.xyz`, but if you do, make sure to include the trailing period, which denotes a fully qualified host name. This also works in the zone file for `my_domain.tld`, but you can also just use `mx0` there, instead of the fully qualified host name.

**SPF records for the domains.** Mail from your users leaves through the mail relay, just like system mail as shown in [the previous guide](freebsd-mail-relay-postfix.md#dns-records-for-the-mail-relay), so each domain needs to authorize the mail relay’s address.

```
@                       IN      TXT     "v=spf1 a:mail-relay.my_domain.tld ~all"
```

This time, the record ends with `~all` rather than `-all`, which only asks receiving servers to treat mail from other addresses as suspicious. Some receiving servers reject mail outright with `-all`, before looking at anything else, and that would lose messages your correspondents forward to others.

**Mail exchange records for the host names.** System mail leaves as `root@my_server.my_domain.tld` and `root@my_vps.my_domain.tld`; in order to support bounces correctly, both host names declare `mx0` as their mail exchange server, since `my_vps` doesn’t receive mail directly.

```
my_server               IN      MX      10      mx0
my_vps                  IN      MX      10      mx0
```

Postfix on `my_server` accepts mail for both host names, as configured [below](#main-configuration-file), and passes it on to whoever receives mail for `root`.

**A name for mail clients.** Mail clients connect to `mail.my_domain.tld`, for both IMAP and submission, with address records of its own, matching those of `my_server`. Like `mail-relay`, it’s a name to keep in sync with the server’s addresses, but it leaves your users’ settings unchanged if the mailboxes ever move to another host.

```
mail                    IN      A       89.67.45.123
mail                    IN      AAAA    1234:5678:9abc:edcb::a
```

These are address records rather than a `CNAME`, because the service records below must not point at an alias.

**Service records for mail clients.** Some mail clients find the servers for an address on their own, by looking up the service records defined in [RFC 6186](https://www.rfc-editor.org/rfc/rfc6186). Each one gives a priority, a weight, a port and a host name; a target of `.` states that the service isn’t offered at all.

```
_submissions._tcp       IN      SRV     0 1 465 mail.my_domain.tld.
_submission._tcp        IN      SRV     0 1 587 mail.my_domain.tld.
_imaps._tcp             IN      SRV     0 1 993 mail.my_domain.tld.
_imap._tcp              IN      SRV     0 0 0   .
_pop3s._tcp             IN      SRV     0 0 0   .
_pop3._tcp              IN      SRV     0 0 0   .
```

None of these records conveys the login name, so tell your users: they log in with their `mail` address from the LDAP directory, which isn’t necessarily their username followed by the domain.

Reload the zones, as shown in [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md).


## Install Postfix with LDAP support

Postfix’s package doesn’t support LDAP by default, so turn on its `LDAP` option. [^1]

[^1]: See [Add a new package](freebsd-poudriere.md#add-a-new-package) in the `poudriere` guide for how to look up a port’s options.

```console
# cat << EOF >> /usr/local/etc/poudriere.d/make.conf

# mail/postfix: find domains and addresses in LDAP
mail_postfix_SET+=LDAP
EOF
```

Then build your packages again.

```console
# poudriere bulk \
    -j my_poudriere-arm64-15-2 \
    -p 2026Q4 \
    -f /usr/local/etc/poudriere.d/pkglist
```

Finally, on `my_server`, upgrade Postfix to the newly built package.

```console
# pkg upgrade postfix
```


## Create Postfix’s service account in the LDAP directory

Create a service account for Postfix, allowed to find domains and addresses, and to read where they go.

```console
# ldap_create_user --system --cn "postfix"                          \
                   --socket-account "postfix"                       \
                   --capability "mail-routing-readers"
```

Postfix connects to the directory over its Unix socket, as the `postfix` system account, so this service account has no password: `--socket-account` maps the `postfix` system account onto it, as shown in the [LDAP guide](freebsd-ldap.md#service-accounts).


## Connect Dovecot to Postfix

Postfix hands incoming mail over to Dovecot through one Unix socket, and asks Dovecot to check the passwords of mail clients through another. Both sockets are defined in a small [configuration fragment](dovecot/usr/local/etc/dovecot/conf.d/10-postfix.conf), which `dovecot.conf` includes from its `conf.d` directory.

```console
# mkdir -p /usr/local/etc/dovecot/conf.d
# cd /usr/local/etc/dovecot/conf.d
# ln -s ../../../../../homelab-documentation/freebsd-server/dovecot/usr/local/etc/dovecot/conf.d/10-postfix.conf
```

Both sockets live in Postfix’s queue directory, where Postfix looks for them, and only the `postfix` account may use them.

```ini
service lmtp {
    unix_listener /var/spool/postfix/private/dovecot-lmtp {
        mode = 0600
        user = postfix
        group = postfix
    }
}

service auth {
    unix_listener /var/spool/postfix/private/auth {
        mode = 0600
        user = postfix
        group = postfix
    }
}
```

Check the configuration, then reload Dovecot.

```console
# doveconf -n > /dev/null
# service dovecot reload
```

Both sockets should now exist.

```console
# ls -l /var/spool/postfix/private/auth /var/spool/postfix/private/dovecot-lmtp
srw-------  1 postfix postfix 0 Dec  6 20:17 /var/spool/postfix/private/auth
srw-------  1 postfix postfix 0 Dec  6 20:17 /var/spool/postfix/private/dovecot-lmtp
```


## Configure Postfix

### LDAP lookup tables

Point a symbolic link at the [directory of LDAP lookup tables](postfix/usr/local/etc/postfix/ldap) in the `homelab-documentation` repository. They’re the same for every later stage of the setup, so they live outside the stage directories.

```console
# cd /usr/local/etc/postfix
# ln -s ../../../../homelab-documentation/freebsd-server/postfix/usr/local/etc/postfix/ldap
```

Each file corresponds to one query against the LDAP directory.

| File                    | Answers                                  |
|-------------------------|------------------------------------------|
| `mailbox_domains.cf`    | Is this a domain with local mailboxes?   |
| `mailbox_alias_maps.cf` | Which mailbox does this alias belong to? |
| `mailbox_maps.cf`       | Does this address have a local mailbox?  |
| `sender_login_maps.cf`  | Which login may send from this address?  |

None of them holds a password: each one connects over the directory’s Unix socket, and authenticates as the system account Postfix runs as.

```ini
server_host = ldapi://%2fvar%2frun%2fopenldap%2fldapi/
version = 3
bind = sasl
sasl_mechs = EXTERNAL
```

That also means a lookup you run as `root` with `postmap`, to check one of these tables by hand, would authenticate as `root` rather than as `postfix`, which would lead to different results. To avoid this sort of inconvenience in your interactive shell sessions as `root`, create a symbolic link to this [`postfix.zsh`](postfix/usr/local/etc/zshrc.d/postfix.zsh) file which overrides the `postmap` command to force the lookup to run as `postfix` whenever `root` queries an LDAP table. [^2]

[^2]: `zsh` loads the files in `/usr/local/etc/zshrc.d` as shown in [Useful command-line tools for FreeBSD](freebsd-command-line-tools.md#configure-zsh).

```console
# cd /usr/local/etc/zshrc.d
# ln -s ../../../../homelab-documentation/freebsd-server/postfix/usr/local/etc/zshrc.d/postfix.zsh
```

### Main configuration file

Point the symbolic link to the main configuration file at [the copy for receiving and submitting mail](postfix/mailboxes/usr/local/etc/postfix/main.cf) in the `homelab-documentation` repository.

```console
# cd /usr/local/etc/postfix
# rm -f main.cf
# ln -s ../../../../homelab-documentation/freebsd-server/postfix/mailboxes/usr/local/etc/postfix/main.cf
```

Here are the parts that differ from the [configuration for relayed system mail](freebsd-mail-relay-postfix.md#send-mail-from-my_server-through-the-relay).

Postfix now listens on public addresses.

```ini
inet_interfaces = all
```

Postfix also accepts mail for the mail relay’s host name, so that bounces to its system mail, sent here by its `MX` record, reach whoever receives mail for `root`, through the same aliases as this machine’s own system mail.

```ini
mydestination = $myhostname
                localhost.$mydomain
                localhost
                my_vps.$mydomain
```

Manually edit this setting to use the correct host name for your mail relay. [^3]

[^3]: For such private edits to configuration files used from the `homelab-documentation` repository with a symbolic link, please consider following the recommended approach for [private configuration tweaks on a dedicated branch](freebsd-private-configuration-tweaks.md#create-a-machine-specific-branch).

Your domains are *virtual* domains: their addresses are entries in the LDAP directory, not accounts on the machine. Every address with a mailbox is handed over to Dovecot, through the LMTP socket from the previous section.

```ini
virtual_mailbox_domains = proxy:ldap:/usr/local/etc/postfix/ldap/mailbox_domains.cf

virtual_alias_maps = proxy:ldap:/usr/local/etc/postfix/ldap/mailbox_alias_maps.cf

virtual_mailbox_maps = proxy:ldap:/usr/local/etc/postfix/ldap/mailbox_maps.cf
virtual_transport = lmtp:unix:private/dovecot-lmtp
```

An alias of a user with a local mailbox is rewritten to their `mail` address before it reaches Dovecot, since that’s the only address Dovecot knows them by.

For incoming mail, Postfix offers encryption on port 25 with your wildcard certificate, without requiring it, since some mail servers on the internet still don’t support it.

```ini
smtpd_tls_cert_file = /usr/local/etc/ssl/certs/${mydomain}_wildcard.pem
smtpd_tls_key_file = /usr/local/etc/ssl/private/${mydomain}_wildcard.key
smtpd_tls_security_level = may
```

For user authentication, passwords are checked by Dovecot, through the dedicated socket from the previous section. Logging in stays off by default in the `main.cf` file, and only the submission ports turn it on.

```ini
smtpd_sasl_type = dovecot
smtpd_sasl_path = private/auth
```

To prevent impersonation by an authenticated user, a couple of settings are needed to enforce that they may only send mail from their own addresses, the ones their LDAP entry accepts incoming mail for.

```ini
smtpd_sender_login_maps = proxy:ldap:/usr/local/etc/postfix/ldap/sender_login_maps.cf

submission_sender_restrictions = reject_authenticated_sender_login_mismatch
                                 permit_sasl_authenticated
                                 reject
```

The `submission_sender_restrictions` list is used only on the submission ports, as set up [below](#submission-ports).

To enhance deliverability of mail from basic mail clients or smart devices, which might omit essential headers like `From`, `Date` or `Message-ID`, Postfix is configured to automatically add such missing headers for authenticated users.

```ini
local_header_rewrite_clients = permit_inet_interfaces
                               permit_sasl_authenticated
```

Additionally, Postfix relays mail to other domains only for authenticated users, and accepts mail from anyone else only for your own domains.

```ini
smtpd_relay_restrictions = permit_mynetworks
                           permit_sasl_authenticated
                           reject_unauth_destination
```

Finally, a few more restrictions are included to refuse some obviously broken or forged mail, such as a mail server without any reverse DNS record, or a sender whose domain doesn’t exist. This is only the first basic step to protect from obvious unsolicited mail; proper spam filtering will be covered in a future guide.


## Submission ports

### Postfix service changes in `master.cf`

As in [the previous guide](freebsd-mail-relay-postfix.md#postfix-service-changes-in-mastercf), `master.cf` is edited in place with `postconf`, rather than used from the `homelab-documentation` repository.

Add a `submission` service on port 587, with StartTLS, and a `submissions` service on port 465, with implicit TLS. Both require encryption, turn on logging in, accept mail only from clients that have logged in, and check that each sender belongs to the login. Their own `syslog_name` tells them apart from port 25 in the logs.

```console
# postconf -M submission/inet="submission inet n - n - - smtpd"
# postconf -P submission/inet/syslog_name=postfix/submission
# postconf -P submission/inet/smtpd_tls_security_level=encrypt
# postconf -P submission/inet/smtpd_sasl_auth_enable=yes
# postconf -P submission/inet/smtpd_client_restrictions=permit_sasl_authenticated,reject
# postconf -P 'submission/inet/smtpd_sender_restrictions=$submission_sender_restrictions'
```

```console
# postconf -M submissions/inet="submissions inet n - n - - smtpd"
# postconf -P submissions/inet/syslog_name=postfix/submissions
# postconf -P submissions/inet/smtpd_tls_wrappermode=yes
# postconf -P submissions/inet/smtpd_tls_security_level=encrypt
# postconf -P submissions/inet/smtpd_sasl_auth_enable=yes
# postconf -P submissions/inet/smtpd_client_restrictions=permit_sasl_authenticated,reject
# postconf -P 'submissions/inet/smtpd_sender_restrictions=$submission_sender_restrictions'
```

Check the result.

```console
# postconf -M submission/inet submissions/inet
```

You should see outputs similar to this:

```
submission inet  n       -       n       -       -       smtpd -o syslog_name=postfix/submission -o smtpd_tls_security_level=encrypt -o smtpd_sasl_auth_enable=yes -o smtpd_client_restrictions=permit_sasl_authenticated,reject -o smtpd_sender_restrictions=$submission_sender_restrictions
submissions inet n       -       n       -       -       smtpd -o syslog_name=postfix/submissions -o smtpd_tls_wrappermode=yes -o smtpd_tls_security_level=encrypt -o smtpd_sasl_auth_enable=yes -o smtpd_client_restrictions=permit_sasl_authenticated,reject -o smtpd_sender_restrictions=$submission_sender_restrictions
```

### Firewall

Make sure `smtp`, `smtps` and `submission`, the service names for ports 25, 465 and 587, are part of `tcp_services` in `/etc/pf.conf`, as in the [sample configuration file](freebsd-firewall.md#sample-pfconf-configuration-file). Then reload the `pf` rules.

```console
# service pf reload
```

### Restart Postfix

Check the configuration, then restart Postfix, since a change to `inet_interfaces` needs a full restart rather than a reload.

```console
# postfix check
# service postfix restart
```

Postfix should now listen on ports 25, 465 and 587, over IPv4 only.

```console
# sockstat -4 -6 -l | grep master
root   master     47801  13 tcp4  *:25                  *:*
root   master     47801  17 tcp4  *:587                 *:*
root   master     47801  20 tcp4  *:465                 *:*
```


## Allowed senders on the mail relay

Every domain your users send from needs its own line in the mail relay’s list of [allowed senders](freebsd-mail-relay-postfix.md#allowed-senders), followed by `postmap`, when you add it to the LDAP directory. Without it, the mail relay refuses their mail, and they get a bounce saying “Sender address rejected”.


## Confirm correct behavior

### Mail from outside reaches a mailbox

From an external account, send a message to `amy@my_domain.tld`. It should reach her inbox, and `/var/log/maillog` should show it handed over to Dovecot, with `relay=my_server.my_domain.tld[private/dovecot-lmtp]` and `status=sent`.

```
postfix/smtpd[25558]: connect from mx1.external-domain.tld[203.0.113.25]
postfix/smtpd[25558]: Anonymous TLS connection established from mx1.external-domain.tld[203.0.113.25]: TLSv1.3 with cipher TLS_AES_128_GCM_SHA256 (128/128 bits) key-exchange x25519 server-signature ECDSA (prime256v1) server-digest SHA256
postfix/smtpd[25558]: C9593D016C: client=mx1.external-domain.tld[203.0.113.25]
postfix/cleanup[26392]: C9593D016C: message-id=<[unique_id]@external-domain.tld>
postfix/qmgr[17505]: C9593D016C: from=<john@external-domain.tld>, size=5590, nrcpt=1 (queue active)
dovecot[65218]: lmtp(27137): Connect from local
dovecot[65218]: lmtp(amy@my_domain.tld)<27137><q8Zk3Lm2Np4Rs6Tu8Vw0Xy>: msgid=<[unique_id]@external-domain.tld>: saved mail to INBOX
dovecot[65218]: lmtp(27137): Disconnect from local: Logged out (state=READY)
postfix/lmtp[26485]: C9593D016C: to=<amy@my_domain.tld>, relay=my_server.my_domain.tld[private/dovecot-lmtp], delay=0.12, delays=0.06/0.01/0.03/0.01, tls=none, dsn=2.0.0, status=sent (250 2.0.0 <amy@my_domain.tld> q8Zk3Lm2Np4Rs6Tu8Vw0Xy Saved)
postfix/qmgr[17505]: C9593D016C: removed
postfix/smtpd[25558]: disconnect from mx1.external-domain.tld[203.0.113.25] ehlo=2 starttls=1 mail=1 rcpt=1 bdat=1 quit=1 commands=7
```

Repeat with one of Amy’s aliases: it should land in the same inbox.

### Submission from a mail client

Prepare the credentials for `AUTH PLAIN`, which expects the login and the password, each preceded by a null byte, encoded in base64.

```console
$ printf '\0amy@my_domain.tld\0amy_password' | base64
```

From your workstation, connect to port 587, and initiate an SMTP session with `ehlo test` and `auth plain [base64_credentials_pasted]`.

```console
$ openssl s_client -connect mail.my_domain.tld:587 -starttls smtp -crlf -quiet -verify_return_error
Connecting to 89.67.45.123
depth=3 C=US, O=Internet Security Research Group, CN=ISRG Root X2
verify return:1
depth=2 C=US, O=ISRG, CN=Root YE
verify return:1
depth=1 C=US, O=Let's Encrypt, CN=YE2
verify return:1
depth=0 CN=my_domain.tld
verify return:1
250 CHUNKING
ehlo test
250-my_server.my_domain.tld
250-PIPELINING
250-SIZE 51200000
250-ETRN
250-AUTH PLAIN LOGIN
250-ENHANCEDSTATUSCODES
250-8BITMIME
250-DSN
250-SMTPUTF8
250-CHUNKING
250 REQUIRETLS
auth plain [base64_credentials_pasted]
235 2.7.0 Authentication successful
```

First, try to send from an address that isn’t Amy’s. Postfix should refuse it.

```console
mail from:<john@my_domain.tld>
250 2.1.0 Ok
rcpt to:<john@external-domain.tld>
553 5.7.1 <john@my_domain.tld>: Sender address rejected: not owned by user amy@my_domain.tld
```

Then send from her own address to an external address.

```console
rset
250 2.0.0 Ok
mail from:<amy@my_domain.tld>
250 2.1.0 Ok
rcpt to:<john@external-domain.tld>
250 2.1.5 Ok
data
354 End data with <CR><LF>.<CR><LF>
From: amy@my_domain.tld
To: john@external-domain.tld
Subject: Submission test

Submission test
.
250 2.0.0 Ok: queued as 6FB72D05DC
quit
221 2.0.0 Bye
```

The message should reach the external address with `amy@my_domain.tld` as its `Return-Path`.

Port 465 works the same way: connect with `openssl s_client -connect mail.my_domain.tld:465 -crlf -quiet -verify_return_error`, without `-starttls smtp`.

### System mail still arrives

Send a message to `root`, as in [the system mail guide](freebsd-system-mail-postfix.md#outbound-mail).

```console
# echo "System mail test" | mail -s "System mail test" root
```

It should reach the address from the `aliases` file, with `root@my_server.my_domain.tld` as its sender.
