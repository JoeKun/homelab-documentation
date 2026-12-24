# Forwarding mail to external addresses with PostSRSd on FreeBSD

Beyond support for local mailboxes, a common feature of a well-rounded mail server is to let addresses in your domains forward their mail elsewhere, such as to someone’s personal address at another provider. This guide extends an existing Postfix setup to accept those addresses, and uses PostSRSd to give forwarded mail a sender that the destination will accept.

This is the fifth step of a multipart mail server setup series.

## Prerequisites

 - Postfix on `my_server`, sending its mail through `my_vps`, following [System mail with Postfix on FreeBSD](freebsd-system-mail-postfix.md) and [Outbound mail relay with Postfix on FreeBSD](freebsd-mail-relay-postfix.md).
 - Postfix on `my_server` also configured to receive mail for your domains and accepting submissions from your users, following [Receiving and submitting mail with Postfix on FreeBSD](freebsd-receiving-and-submitting-mail-postfix.md).
 - Entries in the LDAP directory whose mail redirects elsewhere, following [LDAP directory services with OpenLDAP on FreeBSD](freebsd-ldap.md). This guide uses those from the [sample script](ldap/sample-scripts/ldap_setup_multi_domain_directory_with_sample_entries):
	 - `john@my_domain.tld`, redirected to `john@external-domain.tld`;
	 - the alias domain `my_other_domain.xyz`, where `maria@my_other_domain.xyz` redirects to `maria@external-domain.tld`, and `contact@my_other_domain.xyz` to Amy’s mailbox.


## General approach for forwarding mail

**The LDAP directory decides where mail goes.** An entry with a routing address forwards its mail there, whether it’s an external address or another entry’s mailbox. A domain created as an alias domain only holds such entries.

**Forwarded mail gets a new sender.** Mail forwarded to an external address leaves with a sender rewritten into one of your own domains, which the mail relay accepts, and which passes SPF checks at the destination. This is accomplished using the Sender Rewriting Scheme (SRS) as implemented in [PostSRSd](https://www.freshports.org/mail/postsrsd/).

**Mail your users submit keeps its sender.** Mail from your users already has a sender in your own domains, so it’s kept intact, even when it’s forwarded. Mail from other servers is rewritten, and so is system mail forwarded through the `aliases` file.

**Outbound mail still leaves through `my_vps`.** Nothing changes on the mail relay: its list of allowed senders already covers rewritten senders.


## DNS records for forwarding mail

Make these changes first, so they have time to propagate while you set up the rest.

**Mail exchange records for alias domains.** Each alias domain, such as `my_other_domain.xyz`, needs the same `MX` record as your other domains, as shown in [the previous guide](freebsd-receiving-and-submitting-mail-postfix.md#dns-records-for-receiving-and-submitting-mail).

```
@                       IN      MX      10      mx0.my_domain.tld.
```

**Records for `srs.my_domain.tld`.** Forwarded mail leaves with a sender under `srs.my_domain.tld`, which makes this specific domain the natural destination for bounces and the reference for checking SPF.

```
srs                     IN      MX      10      mx0
srs                     IN      TXT     "v=spf1 a:mail-relay.my_domain.tld ~all"
```

Reload the zones, as shown in [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md).


## Install PostSRSd

Add PostSRSd to the list of packages built by `poudriere`.

```console
# cat << EOF >> /usr/local/etc/poudriere.d/pkglist
mail/postsrsd
EOF
```

And build your packages again.

```console
# poudriere bulk \
    -j my_poudriere-arm64-15-2 \
    -p 2026Q4 \
    -f /usr/local/etc/poudriere.d/pkglist
```

Finally, on `my_server`, install the package.

```console
# pkg install postsrsd
```


## Configure PostSRSd

### Configuration file

Point a symbolic link at the [configuration file](postsrsd/usr/local/etc/postsrsd.conf) in the `homelab-documentation` repository.

```console
# cd /usr/local/etc
# rm -f postsrsd.conf
# ln -s ../../../homelab-documentation/freebsd-server/postsrsd/usr/local/etc/postsrsd.conf
```

It names the domain used for rewritten senders.

```ini
srs-domain = "srs.my_domain.tld"
```

Manually edit this setting to use your real domain name. [^1]

[^1]: For such private edits to configuration files used from the `homelab-documentation` repository with a symbolic link, please consider following the recommended approach for [private configuration tweaks on a dedicated branch](freebsd-private-configuration-tweaks.md#create-a-machine-specific-branch).

One important thing to note about this configuration is that Postfix can interface with PostSRSd through a socket in its queue directory.

```ini
socketmap = unix:/var/spool/postfix/srs
```

Postfix’s own `main.cf` refers to this socket simply as `srs`.

### Secret

PostSRSd signs every rewritten address with a secret, so that nobody else can forge one to use your server as a relay for bounces. Generate this secret with random data, readable by `root` only.

```console
# (umask 077 && LC_ALL=C tr -cd '[:alnum:]' < /dev/random | head -c 32 > /usr/local/etc/postsrsd.secret)
```

### Start PostSRSd

Enable the `postsrsd` service.

```console
# cat << EOF > /usr/local/etc/rc.conf.d/postsrsd
# /usr/local/etc/rc.conf.d/postsrsd: system configuration for postsrsd

postsrsd_enable="YES"
EOF
```

Then start it.

```console
# service postsrsd start
```

`postsrsd`’s main process runs as `root`, to create the socket and read the secret. It answers each connection in a child process that runs as the `mailnull` account, in a `chroot` environment at `/var/db/postsrsd`. The `srs` socket for Postfix should now exist.

```console
# ls -l /var/spool/postfix/srs
srwxrwxrwx  1 root  postfix  0 Dec 18 23:35 /var/spool/postfix/srs
```


## Configure Postfix

### LDAP lookup tables

The [directory of LDAP lookup tables](postfix/usr/local/etc/postfix/ldap) linked in [the previous guide](freebsd-receiving-and-submitting-mail-postfix.md#ldap-lookup-tables) includes two additional files to support forwarding.

| File               | Answers                                                  |
|--------------------|----------------------------------------------------------|
| `alias_domains.cf` | Is this a domain whose addresses all redirect elsewhere? |
| `alias_maps.cf`    | Where does this address redirect to?                     |

### Main configuration file

Point the symbolic link to the main configuration file at [the copy for mailboxes and forwarding](postfix/mailboxes-forwarding/usr/local/etc/postfix/main.cf) in the `homelab-documentation` repository.

```console
# cd /usr/local/etc/postfix
# rm -f main.cf
# ln -s ../../../../homelab-documentation/freebsd-server/postfix/mailboxes-forwarding/usr/local/etc/postfix/main.cf
```

As with the previous copy, manually edit `mydestination` to use the correct host name for your mail relay. [^1]

Here are the parts that differ from the [configuration for receiving and submitting mail](freebsd-receiving-and-submitting-mail-postfix.md#main-configuration-file).

A domain either holds mailboxes or only aliases, and an address either has a local mailbox or redirects somewhere else. Postfix also accepts mail for `srs.my_domain.tld`, as an alias domain, so that bounces to rewritten senders reach PostSRSd.

```ini
virtual_mailbox_domains = proxy:ldap:/usr/local/etc/postfix/ldap/mailbox_domains.cf
virtual_alias_domains = proxy:ldap:/usr/local/etc/postfix/ldap/alias_domains.cf
                        srs.$mydomain

virtual_alias_maps = proxy:ldap:/usr/local/etc/postfix/ldap/alias_maps.cf
                     proxy:ldap:/usr/local/etc/postfix/ldap/mailbox_alias_maps.cf
```

Postfix looks up senders and recipients in PostSRSd, through its socket.

```ini
sender_canonical_maps = socketmap:unix:srs:forward
sender_canonical_classes = envelope_sender

recipient_canonical_maps = socketmap:unix:srs:reverse
recipient_canonical_classes = envelope_recipient, header_recipient
```

Postfix rewrites the sender while receiving a message, before it knows whether the message will be forwarded. So mail from outside delivered into a local mailbox also gets a rewritten sender, visible in its `Return-Path` header. Local delivery doesn’t require this, but some of the alternatives considered that would avoid this quirk come with more moving parts to maintain. [^2]

[^2]: Two alternatives were considered. The first one revolves around PostSRSd’s milter, used instead of lookup tables; it skips messages whose recipients are all local, but it checks them before aliases are expanded: an address in your own domain that forwards elsewhere looks local, so its mail would leave without a rewritten sender. The second one involves rewriting on `my_vps` instead, where mail leaves, and would only touch forwarded mail; but it requires PostSRSd on both machines, sharing a secret, and `my_vps` would have to accept outside senders from `my_server`.

In the end, this guide makes a small trade-off in the name of simplicity, accepting this rewritten sender for outside mail delivered to a local mailbox, because it’s fairly minor and cosmetic. The message’s `From` header, which mail clients show and reply to, is left alone. And anything sent back to the rewritten sender, such as a bounce, still reaches the original one, since PostSRSd resolves it back to the real sender address.

### Postfix service changes in `master.cf`

Only mail from other servers, arriving on port 25, requires this sender rewriting scheme. So the submission ports, and `pickup`, which receives mail submitted on this machine with `sendmail`, hand their mail to a second `cleanup` service that doesn’t interface with PostSRSd. Mail that Postfix forwards itself, such as `root`’s mail through the `aliases` file, goes back through the default `cleanup` service, so its sender is rewritten like that of any other forwarded message.

```console
# postconf -M cleanup-no-srs/unix="cleanup-no-srs unix n - n - 0 cleanup"
# postconf -P "cleanup-no-srs/unix/sender_canonical_maps="
# postconf -P "pickup/unix/cleanup_service_name=cleanup-no-srs"
# postconf -P "submission/inet/cleanup_service_name=cleanup-no-srs"
# postconf -P "submissions/inet/cleanup_service_name=cleanup-no-srs"
```

Check the changed entries with `postconf -M`; you should see output similar to this.

```console
# postconf -M cleanup-no-srs/unix pickup/unix submission/inet submissions/inet
submission inet  n       -       n       -       -       smtpd -o syslog_name=postfix/submission -o smtpd_tls_security_level=encrypt -o smtpd_sasl_auth_enable=yes -o smtpd_client_restrictions=permit_sasl_authenticated,reject -o smtpd_sender_restrictions=$submission_sender_restrictions -o cleanup_service_name=cleanup-no-srs
submissions inet n       -       n       -       -       smtpd -o syslog_name=postfix/submissions -o smtpd_tls_wrappermode=yes -o smtpd_tls_security_level=encrypt -o smtpd_sasl_auth_enable=yes -o smtpd_client_restrictions=permit_sasl_authenticated,reject -o smtpd_sender_restrictions=$submission_sender_restrictions -o cleanup_service_name=cleanup-no-srs
pickup     unix  n       -       n       60      1       pickup -o cleanup_service_name=cleanup-no-srs
cleanup-no-srs unix n    -       n       -       0       cleanup -o sender_canonical_maps=
```

This depends on a clear pattern of how mail enters Postfix. Outside mail resent from this machine through `sendmail`, such as by a mail filter forwarding a message, keeps its original sender, and the mail relay refuses it. And mail from your own users sent through port 25, such as by a webmail application trusted because it runs on this machine, gets a rewritten sender, and fails DMARC checks at the destination; such applications should submit on port 587 with the user’s login instead.

### Reload Postfix

Check the configuration, then reload Postfix.

```console
# postfix check
# service postfix reload
```


## Allowed senders on the mail relay

Nothing changes on `my_vps` for `srs.my_domain.tld`: each domain in its list of [allowed senders](freebsd-mail-relay-postfix.md#allowed-senders) also covers its subdomains. An alias domain that only receives mail doesn’t need a line either.


## Confirm correct behavior

### Forwarded mail passes SPF at the destination

From an external account like `bob@another-domain.tld`, send a message to `john@my_domain.tld`, whose mail forwards to `john@external-domain.tld`. In the headers of the message John receives, SPF should pass for a sender under `srs.my_domain.tld`, at the address of `my_vps`. DMARC passes too, through the original sender’s DKIM signature, which forwarding leaves intact.

```
Return-Path: <SRS0=-4JC=KG=another-domain.tld=bob@srs.my_domain.tld>
[…]
Authentication-Results: mx.google.com;
       dkim=pass header.i=@another-domain.tld header.s=selector1 header.b=AbCdEfGh;
       spf=pass (google.com: domain of srs0=-4jc=kg=another-domain.tld=bob@srs.my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom="SRS0=-4JC=KG=another-domain.tld=bob@srs.my_domain.tld";
       dmarc=pass (p=QUARANTINE sp=REJECT dis=NONE) header.from=another-domain.tld
```

Repeat with `maria@my_other_domain.xyz`, in the alias domain: it should reach `maria@external-domain.tld` the same way. And a message to `contact@my_other_domain.xyz` should land in Amy’s inbox.

### Mail from outside reaches a mailbox

From an external account, send a message to `amy@my_domain.tld`. It should still reach her inbox, now with a `Return-Path` header showing the sender rewritten under `srs.my_domain.tld`. Its `From` header still shows the original sender.

```
Return-Path: <SRS0=-4JC=KG=another-domain.tld=bob@srs.my_domain.tld>
Delivered-To: amy@my_domain.tld
[…]
From: Bob <bob@another-domain.tld>
[…]
To: <amy@my_domain.tld>
```

### Bounces reach the original sender

Copy the rewritten sender from the `Return-Path` header of the message Amy just received, and send a message from it on `my_server`, to an address that doesn’t exist at an external mail provider.

```console
# echo "Bounce test" | sendmail -f 'SRS0=-4JC=KG=another-domain.tld=bob@srs.my_domain.tld' no-such-user@external-domain.tld
```

The provider should send a bounce to the rewritten sender, which PostSRSd turns back into Bob’s address, so the bounce should reach `bob@another-domain.tld` shortly after.

### Submitted mail keeps its sender

As in [the previous guide](freebsd-receiving-and-submitting-mail-postfix.md#submission-from-a-mail-client), log in as Amy on port 587, and send a message from her own address to `john@my_domain.tld`. It should reach John with `amy@my_domain.tld` as its `Return-Path`: mail submitted by your users keeps its sender, even when it’s forwarded.

```
Return-Path: <amy@my_domain.tld>
[…]
Authentication-Results: mx.google.com;
       spf=pass (google.com: domain of amy@my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom=amy@my_domain.tld
```

Unlike in the headers for Bob’s message earlier, these headers don’t mention anything about DKIM or DMARC: that’s because `my_domain.tld` neither signs its mail with DKIM nor publishes a DMARC policy yet. This is covered in greater detail in [Authenticating mail with DKIM and DMARC on FreeBSD](freebsd-mail-authentication-dkim-dmarc.md).

### System mail is forwarded

Send a message to `root`, as in [the system mail guide](freebsd-system-mail-postfix.md#outbound-mail).

```console
# echo "System mail test" | mail -s "System mail test" root
```

It should reach the address from the `aliases` file. Like any forwarded message, it arrives with a sender rewritten under `srs.my_domain.tld`, while its `From` header still shows `root@my_server.my_domain.tld`.

```
Return-Path: <SRS0=oS_p=KG=my_server.my_domain.tld=root@srs.my_domain.tld>
[…]
Authentication-Results: mx.google.com;
       spf=pass (google.com: domain of srs0=os_p=kg=my_server.my_domain.tld=root@srs.my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom="SRS0=oS_p=KG=my_server.my_domain.tld=root@srs.my_domain.tld"
[…]
From: Administrator <root@my_server.my_domain.tld>
```
