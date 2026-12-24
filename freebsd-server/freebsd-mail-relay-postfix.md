# Outbound mail relay with Postfix on FreeBSD

Many residential internet service providers block outbound connections to port 25, which is the port mail servers use to deliver mail to each other. A server at home with a mail server like Postfix can then deliver mail locally, but its mail for any external address will remain stuck in the local mail queue.

This guide works around that block with a small virtual private server (also known as a VPS) in the public cloud. Postfix on the VPS relays all outbound mail from your home server, and nothing else.

This is the second step of a multipart mail server setup series. Later guides build on this setup for both machines.

## Prerequisites

 - A minimal Postfix setup on your homelab server, following the previous guide in this series: [System mail with Postfix on FreeBSD](freebsd-system-mail-postfix.md). We’ll call that machine `my_server`.
 - A virtual private server in a public cloud with its outbound port 25 open. We’ll call that machine `my_vps`. [^1]
	 - You may need to open a service request with your cloud provider to get them to open your outbound port 25. [^2]
	 - You will also likely need to open a separate service request to get them to create a reverse DNS `PTR` record for your VPS’s public IP address. [^3]
	 - Finally, `my_vps` also needs a wildcard certificate for your domain, which we’ll call `my_domain.tld`, following the guide [SSL/TLS certificates with Let’s Encrypt on FreeBSD](freebsd-ssl-tls-lets-encrypt.md).

[^1]: Personally, I opted for Oracle Cloud because of their pretty generous always-free resources, especially if you’re willing to use their Ampere A1-based cloud instance. See [Oracle Free VPS: Always Free Limits and Setup Guide](https://alexisamz.com/en/blog/oracle-vps-free) for more information. However, I could not manage to provision an instance while on the *Always Free* tier, so I opted to upgrade to the *Pay As You Go* tier, which gave priority to my request for provisioning one of these always-free cloud instances. The VPS has remained completely free for me all along.

[^2]: While [Oracle Cloud’s documentation](https://docs.oracle.com/en-us/iaas/Content/Network/Troubleshoot/vcn_troubleshooting.htm#outbound-smtp-is-blocked) states that the outbound port 25 is closed for new tenancies, it also suggests opening a service limits request to obtain an exemption.

[^3]: The Oracle Cloud’s documentation article on [Reverse DNS (PTR)](https://docs.oracle.com/en-us/iaas/Content/Network/Concepts/reverse_dns.htm) briefly explains the process for requesting that a PTR record be established for cloud IP addresses.


## General approach for the mail relay

**`my_server` sends to `my_vps` on port 465.** That’s the port reserved for submitting mail with implicit TLS: the connection is encrypted from its very first byte, and internet service providers usually leave it open. `my_vps` then delivers the mail to each recipient’s mail server, on port 25, as `my_server` would have done itself.

**`my_server` authenticates with a TLS client certificate.** It presents a dedicated, self-signed certificate, and `my_vps` recognizes it by the fingerprint of its public key. There is no password to store, and no authentication daemon to run on `my_vps`.

**`my_server` verifies `my_vps` in turn.** It only talks to a server presenting a valid certificate for the relay’s name, so it never presents its own certificate to an impostor.

**`my_vps` relays narrowly.** It relays for `my_server`’s certificate only, accepts only senders in our own domains, and limits how much mail it accepts per minute. It isn’t a mail exchanger for any domain, so it doesn’t listen on port 25 at all.

**A dedicated domain name for mail relay.** `my_server` reaches the relay as `mail-relay.my_domain.tld` rather than as `my_vps.my_domain.tld`, so that replacing the VPS later only means updating one address record.


## DNS records for the mail relay

First, make sure to get the basics for `my_vps`, by creating its own essential DNS records, exactly as shown in [the previous guide](freebsd-system-mail-postfix.md#essential-dns-records); just apply those instructions again, this time for `my_vps` instead of `my_server`.

Then comes the setup specific to using `my_vps` as a mail relay. Add an address record for the mail relay’s name, with the address of `my_vps`, in the zone file for `my_domain.tld`, as shown in [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md#address-and-canonical-name-records).

```
mail-relay              IN      A       45.123.89.67
```

Mail from `my_server` will reach receiving servers from the address of `my_vps`, so the SPF record for `my_server.my_domain.tld` from [the previous guide](freebsd-system-mail-postfix.md#essential-dns-records) has to be modified to authorize that address instead of its own.

```
my_server               IN      TXT     "v=spf1 a:mail-relay.my_domain.tld -all"
```

The `a:mail-relay.my_domain.tld` mechanism authorizes the addresses of the mail relay’s own address records.

The last component of the SPF record, `-all`, instructs receiving servers to reject mail from any other address outright. That’s the right policy for a host name, which only ever sends its own system mail, and always through the mail relay.


## Create a client certificate on `my_server`

Create a dedicated, long-lived, self-signed certificate for `my_server` to authenticate with, using ML-DSA, a post-quantum signature algorithm.

```console
# openssl req -x509 -noenc \
    -newkey mldsa65 \
    -days 36500 \
    -subj "/CN=my_server.my_domain.tld" \
    -keyout /usr/local/etc/ssl/private/postfix-relay-client.key \
    -out /usr/local/etc/ssl/certs/postfix-relay-client.pem
# chmod 600 /usr/local/etc/ssl/private/postfix-relay-client.key
```

Then print the SHA-256 fingerprint of its public key, which you’ll need on `my_vps`.

```console
# openssl x509 -in /usr/local/etc/ssl/certs/postfix-relay-client.pem -noout -pubkey \
    | openssl pkey -pubin -outform DER \
    | openssl dgst -sha256 -c
```

You should see output similar to this.

```
SHA2-256(stdin)= ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89
```

You’ll need to use this fingerprint later on the `my_vps` machine.


## Set up the mail relay on `my_vps`

### Main configuration file

Point the symbolic link to the main configuration file at [the copy for the mail relay](postfix/vps-relay/usr/local/etc/postfix/main.cf) in the `homelab-documentation` repository.

```console
# cd /usr/local/etc/postfix
# rm -f main.cf
# ln -s ../../../../homelab-documentation/freebsd-server/postfix/vps-relay/usr/local/etc/postfix/main.cf
```

Here are the parts that differ from the system mail configuration.

Postfix now listens on public addresses, for the relay.

```ini
inet_interfaces = all
```

`my_vps` presents its wildcard certificate, asks every client for a certificate of its own, and relays only for a client whose public key fingerprint is listed in `relay_clientcerts`.

```ini
smtpd_tls_cert_file = /usr/local/etc/ssl/certs/${mydomain}_wildcard.pem
smtpd_tls_key_file = /usr/local/etc/ssl/private/${mydomain}_wildcard.key

smtpd_tls_ask_ccert = yes
smtpd_tls_fingerprint_digest = sha256
relay_clientcerts = $default_database_type:/usr/local/etc/postfix/relay_clientcerts

smtpd_relay_restrictions = permit_tls_clientcerts,
                           reject
```

Make sure the two paths in `smtpd_tls_cert_file` and `smtpd_tls_key_file` point at your own certificate; they map closely to what you get with Let’s Encrypt following [the guide on SSL/TLS certificates](freebsd-ssl-tls-lets-encrypt.md#create-symbolic-links-to-certificate-in-usrlocaletcssl).

`permit_tls_clientcerts` only compares fingerprints, so it accepts `my_server`’s self-signed certificate even though it’s not recognized by any certificate authority.

Only senders in our own domains are accepted, so that a compromised `my_server` can’t send mail as anyone else.

```ini
smtpd_sender_restrictions = check_sender_access $default_database_type:/usr/local/etc/postfix/relay_senders,
                            reject
```

The mail relay accepts messages of up to about 50 MB, the same limit `my_server` will have once it receives mail, later in this series. With a lower limit here, `my_server` would accept larger messages, only to bounce them.

```ini
message_size_limit = 51200000
```

Generous rate limits act as a backstop against a compromised `my_server`. Exceeding such a rate limit leads to a temporary refusal, so `my_server` keeps the mail in its queue, and tries again later.

```ini
smtpd_client_message_rate_limit = 300
smtpd_client_recipient_rate_limit = 1000
```

These limits count messages and recipients per minute, and `my_vps` sees all of `my_server`’s mail as coming from a single client.

Finally, `my_vps` waits two seconds between deliveries to the same domain.

```ini
smtp_destination_rate_delay = 2s
smtp_destination_concurrency_failed_cohort_limit = 10
```

Mail providers limit how much mail they accept too: Gmail, for example, accepts [60 messages per minute](https://knowledge.workspace.google.com/admin/gmail/gmail-receiving-limits-in-google-workspace) for a single mailbox. A misbehaving cron job can send a lot more than that, and the provider may then turn away other mail for that mailbox too. With this delay, `my_vps` makes at most 30 deliveries per minute to each domain, and the rest waits in its queue.

The second setting goes with the delay: without it, a single failed connection would make Postfix put off all mail for that domain.

### Allowed client certificates

Create a symbolic link to the [list of allowed client certificates](postfix/vps-relay/usr/local/etc/postfix/relay_clientcerts).

```console
# cd /usr/local/etc/postfix
# ln -s ../../../../homelab-documentation/freebsd-server/postfix/vps-relay/usr/local/etc/postfix/relay_clientcerts
```

Replace the placeholder fingerprint with the one you printed on `my_server`. [^4]

[^4]: For such private edits to configuration files used from the `homelab-documentation` repository with a symbolic link, please consider following the recommended approach for [private configuration tweaks on a dedicated branch](freebsd-private-configuration-tweaks.md#create-a-machine-specific-branch).

```
ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89:ab:cd:ef:01:23:45:67:89 my_server.my_domain.tld
```

### Allowed senders

Create a symbolic link to the [list of allowed senders](postfix/vps-relay/usr/local/etc/postfix/relay_senders).

```console
# cd /usr/local/etc/postfix
# ln -s ../../../../homelab-documentation/freebsd-server/postfix/vps-relay/usr/local/etc/postfix/relay_senders
```

It lists our own domains, and `<>`, which stands for the empty sender of bounces.

```
my_domain.tld           OK
my_other_domain.xyz     OK
<>                      OK
```

Each domain also covers its subdomains, such as `my_server.my_domain.tld`, the sender domain of `my_server`’s system mail. Adjust the list to your own domains.

Then build the databases for both lookup tables.

```console
# postmap /usr/local/etc/postfix/relay_clientcerts
# postmap /usr/local/etc/postfix/relay_senders
```

### Postfix service changes in `master.cf`

Rather than including full copies of `master.cf` files in the `homelab-documentation` repository, this guide relies on using the `postconf` command to edit the `master.cf` file in place, as a regular file.

Turn off the `smtp` service on port 25, by commenting it out, since `my_vps` isn’t a mail exchanger for any domain.

```console
# postconf -M# smtp/inet
```

Then add a `submissions` service on port 465, with implicit TLS, which refuses mail from any client without `my_server`’s certificate, even for addresses on `my_vps` itself.

```console
# postconf -M submissions/inet="submissions inet n - n - - smtpd"
# postconf -P submissions/inet/smtpd_tls_wrappermode=yes
# postconf -P submissions/inet/smtpd_client_restrictions=permit_tls_clientcerts,reject
```

Check the result.

```console
# postconf -M | grep -i smtp
submissions inet n       -       n       -       -       smtpd -o smtpd_tls_wrappermode=yes -o smtpd_client_restrictions=permit_tls_clientcerts,reject
smtp       unix  -       -       n       -       -       smtp
relay      unix  -       -       n       -       -       smtp -o syslog_name=${multi_instance_name?{$multi_instance_name}:{postfix}}/$service_name
```

### Firewall

Make sure `smtps`, the service name for port 465, is part of `tcp_services` in `/etc/pf.conf`, as in the [sample configuration file](freebsd-firewall.md#sample-pfconf-configuration-file). You may also remove `smtp` from `tcp_services`, since `my_vps` doesn’t listen on port 25.

Then reload the `pf` rules.

```console
# service pf reload
```

### Restart Postfix

Check the configuration, then restart Postfix, since a change to `inet_interfaces` needs a full restart rather than a reload.

```console
# postfix check
# service postfix restart
```

Postfix should now listen on port 465 only.

```console
# sockstat -4 -6 -l | grep master
root     master      7701 13 tcp4  *:465                 *:*
root     master      7701 14 tcp6  *:465                 *:*
```


## Send mail from `my_server` through the relay

Point the symbolic link to the main configuration file at [the copy for relayed system mail](postfix/system-mail-relayed/usr/local/etc/postfix/main.cf) in the `homelab-documentation` repository.

```console
# cd /usr/local/etc/postfix
# rm -f main.cf
# ln -s ../../../../homelab-documentation/freebsd-server/postfix/system-mail-relayed/usr/local/etc/postfix/main.cf
```

It’s identical to the system mail configuration, apart from its outbound mail section. All mail for other machines goes to the relay, on port 465, with implicit TLS; the brackets tell Postfix to connect to `mail-relay.my_domain.tld` itself, instead of looking up its `MX` records.

```ini
relayhost = [mail-relay.$mydomain]:465
smtp_tls_wrappermode = yes
```

This assumes the mail relay is named `mail-relay` in the same domain as this machine; edit it if yours isn’t.

Postfix requires a certificate valid for that name, checked against the base system’s trust store, and presents its own client certificate.

```ini
smtp_tls_security_level = secure
smtp_tls_CApath = /etc/ssl/certs

smtp_tls_cert_file = /usr/local/etc/ssl/certs/postfix-relay-client.pem
smtp_tls_key_file = /usr/local/etc/ssl/private/postfix-relay-client.key
```

Check the configuration, then reload Postfix.

```console
# postfix check
# service postfix reload
```


## Confirm correct behavior

### The mail relay refuses other clients

From any machine, connect to the relay without a client certificate, and initiate an SMTP session with `ehlo test` and `mail from:<root@my_server.my_domain.tld>`.

```console
$ openssl s_client -connect mail-relay.my_domain.tld:465 -crlf -quiet
Connecting to 45.123.89.67
depth=3 C=US, O=Internet Security Research Group, CN=ISRG Root X2
verify return:1
depth=2 C=US, O=ISRG, CN=Root YE
verify return:1
depth=1 C=US, O=Let's Encrypt, CN=YE1
verify return:1
depth=0 CN=my_domain.tld
verify return:1
220 my_vps.my_domain.tld ESMTP Postfix
ehlo test
250-my_vps.my_domain.tld
250-PIPELINING
250-SIZE 51200000
250-VRFY
250-ETRN
250-ENHANCEDSTATUSCODES
250-8BITMIME
250-DSN
250-SMTPUTF8
250-CHUNKING
250 REQUIRETLS
mail from:<root@my_server.my_domain.tld>
250 2.1.0 Ok
```

Then try to send a message to `root` on `my_vps`. The mail relay should refuse the recipient, even though the address is local to `my_vps`.

```
rcpt to:<root@my_vps.my_domain.tld>
554 5.7.1 <my_server.my_domain.tld[89.67.45.123]>: Client host rejected: Access denied
```

In the `/var/log/maillog` file on `my_vps`, you should see logs similar to this (date and time omitted).

```
postfix/smtpd[69591]: connect from my_server.my_domain.tld[89.67.45.123]
postfix/smtpd[69591]: Anonymous TLS connection established from my_server.my_domain.tld[89.67.45.123]: TLSv1.3 with cipher TLS_AES_256_GCM_SHA384 (256/256 bits) key-exchange X25519MLKEM768 server-signature ECDSA (prime256v1) server-digest SHA256
postfix/smtpd[69591]: NOQUEUE: reject: RCPT from my_server.my_domain.tld[89.67.45.123]: 554 5.7.1 <my_server.my_domain.tld[89.67.45.123]>: Client host rejected: Access denied; from=<root@my_server.my_domain.tld> to=<root@my_vps.my_domain.tld> proto=ESMTP helo=<test>
```

### Mail leaves through the relay

On `my_server`, if a message from the previous guide is still waiting in the queue, ask Postfix to try delivering it again right away.

```console
# postqueue -f
```

Otherwise, send a new message to `root`.

```console
# echo "Relayed delivery test" | mail -s "Relayed delivery test" root
```

The message should reach the address from the `aliases` file within moments. On `my_server`, `/var/log/maillog` should show a verified TLS connection to the relay on port 465, and a line with `status=sent`.

```
postfix/pickup[86724]: E3C9278C: uid=0 from=<root>
postfix/cleanup[96476]: E3C9278C: message-id=<[date_time].E3C9278C@my_server.my_domain.tld>
postfix/qmgr[43583]: E3C9278C: from=<root@my_server.my_domain.tld>, size=343, nrcpt=1 (queue active)
postfix/cleanup[96476]: EAD2A78D: message-id=<[date_time].E3C9278C@my_server.my_domain.tld>
postfix/local[97039]: E3C9278C: to=<root@my_server.my_domain.tld>, orig_to=<root>, relay=local, delay=0.05, delays=0.03/0.01/0/0, dsn=2.0.0, status=sent (forwarded as EAD2A78D)
postfix/qmgr[43583]: EAD2A78D: from=<root@my_server.my_domain.tld>, size=476, nrcpt=1 (queue active)
postfix/qmgr[43583]: E3C9278C: removed
postfix/smtp[97306]: Verified TLS connection established to mail-relay.my_domain.tld[45.123.89.67]:465: TLSv1.3 with cipher TLS_AES_256_GCM_SHA384 (256/256 bits) key-exchange X25519MLKEM768 server-signature ECDSA (prime256v1) server-digest SHA256 client-signature ML-DSA-65
postfix/smtp[97306]: EAD2A78D: to=<john@external-domain.tld>, orig_to=<root>, relay=mail-relay.my_domain.tld[45.123.89.67]:465, delay=0.59, delays=0/0.02/0.49/0.07, tls=secure, dsn=2.0.0, status=sent (250 2.0.0 Ok: queued as 7B829538)
postfix/qmgr[43583]: EAD2A78D: removed
```

On `my_vps`, `/var/log/maillog` should show the connection from `my_server`, the message being accepted, and its delivery to the recipient’s mail server.

```
postfix/smtpd[32221]: connect from my_server.my_domain.tld[89.67.45.123]
postfix/smtpd[32221]: Untrusted TLS connection established from my_server.my_domain.tld[89.67.45.123]: TLSv1.3 with cipher TLS_AES_256_GCM_SHA384 (256/256 bits) key-exchange X25519MLKEM768 server-signature ECDSA (prime256v1) server-digest SHA256 client-signature ML-DSA-65
postfix/smtpd[32221]: 7B829538: client=my_server.my_domain.tld[89.67.45.123]
postfix/cleanup[33595]: 7B829538: message-id=<[date_time].E3C9278C@my_server.my_domain.tld>
postfix/qmgr[29849]: 7B829538: from=<root@my_server.my_domain.tld>, size=707, nrcpt=1 (queue active)
postfix/smtpd[32221]: disconnect from my_server.my_domain.tld[89.67.45.123] ehlo=1 mail=1 rcpt=1 data=1 quit=1 commands=5
postfix/smtp[33658]: Trusted TLS connection established to mx1.external-domain.tld[203.0.113.25]:25: TLSv1.3 with cipher TLS_AES_256_GCM_SHA384 (256/256 bits) key-exchange X25519MLKEM768 server-signature ECDSA (prime256v1) server-digest SHA256
postfix/smtp[33658]: 7B829538: to=<john@external-domain.tld>, relay=mx1.external-domain.tld[203.0.113.25]:25, delay=1.4, delays=0.04/0.01/0.5/0.82, tls=may, dsn=2.0.0, status=sent (250 2.0.0 Ok: queued as 4dL2mW8pKtz5Qv)
postfix/qmgr[29849]: 7B829538: removed
```

The log line that says “Untrusted TLS connection” is actually expected. Here, “Untrusted” only means no certificate authority vouches for `my_server`’s self-signed certificate, and the mail relay recognizes it by its fingerprint instead.

The message’s headers should show it passing through `my_vps`, and passing SPF checks for the address of `my_vps`.

```
ARC-Authentication-Results: i=1; mx1.external-domain.tld;
       spf=pass (external-domain.tld: domain of root@my_server.my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom=root@my_server.my_domain.tld
Return-Path: <root@my_server.my_domain.tld>
Received: from my_vps.my_domain.tld (my_vps.my_domain.tld. [45.123.89.67])
        by mx1.external-domain.tld with ESMTPS id 4dL2mW8pKtz5Qv
        for <john@external-domain.tld>
        (version=TLS1_3 cipher=TLS_AES_256_GCM_SHA384 bits=256/256);
        [Date / Time]
Received-SPF: pass (external-domain.tld: domain of root@my_server.my_domain.tld designates 45.123.89.67 as permitted sender) client-ip=45.123.89.67;
Authentication-Results: mx1.external-domain.tld;
       spf=pass (external-domain.tld: domain of root@my_server.my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom=root@my_server.my_domain.tld
Received: from my_server.my_domain.tld (my_server.my_domain.tld [89.67.45.123])
	by my_vps.my_domain.tld (Postfix) with ESMTPS id 7B829538
	for <john@external-domain.tld>; [Date / Time]
```

### The mail relay refuses other senders

On `my_server`, send a message with an envelope sender outside our own domains, such as the external address `root` is aliased to.

```console
# echo "Forged sender test" | sendmail -f john@external-domain.tld root
```

The relay should refuse it, and `my_server` should return it to the sender, so a delivery failure notification should reach that external address shortly after. On `my_server`, `/var/log/maillog` should show the mail relay’s refusal.

```
postfix/pickup[86724]: 1C6B0B9E: uid=0 from=<john@external-domain.tld>
postfix/cleanup[34575]: 1C6B0B9E: message-id=<[date_time].1C6B0B9E@my_server.my_domain.tld>
postfix/qmgr[43583]: 1C6B0B9E: from=<john@external-domain.tld>, size=281, nrcpt=1 (queue active)
postfix/cleanup[34575]: 23699B9F: message-id=<[date_time].1C6B0B9E@my_server.my_domain.tld>
postfix/local[35489]: 1C6B0B9E: to=<root@my_server.my_domain.tld>, orig_to=<root>, relay=local, delay=0.05, delays=0.03/0.01/0/0, dsn=2.0.0, status=sent (forwarded as 23699B9F)
postfix/qmgr[43583]: 23699B9F: from=<john@external-domain.tld>, size=414, nrcpt=1 (queue active)
postfix/qmgr[43583]: 1C6B0B9E: removed
postfix/smtp[35962]: Verified TLS connection established to mail-relay.my_domain.tld[45.123.89.67]:465: TLSv1.3 with cipher TLS_AES_256_GCM_SHA384 (256/256 bits) key-exchange X25519MLKEM768 server-signature ECDSA (prime256v1) server-digest SHA256 client-signature ML-DSA-65
postfix/smtp[35962]: 23699B9F: to=<john@external-domain.tld>, orig_to=<root>, relay=mail-relay.my_domain.tld[45.123.89.67]:465, delay=0.4, delays=0/0.02/0.32/0.05, tls=secure, dsn=5.7.1, status=bounced (host mail-relay.my_domain.tld[45.123.89.67] said: 554 5.7.1 <john@external-domain.tld>: Sender address rejected: Access denied (in reply to RCPT TO command))
postfix/bounce[35976]: 23699B9F: sender non-delivery notification: 8CC64BA0
postfix/cleanup[34575]: 8CC64BA0: message-id=<[date_time].8CC64BA0@my_server.my_domain.tld>
postfix/qmgr[43583]: 8CC64BA0: from=<>, size=2561, nrcpt=1 (queue active)
postfix/qmgr[43583]: 23699B9F: removed
postfix/smtp[35962]: Verified TLS connection established to mail-relay.my_domain.tld[45.123.89.67]:465: TLSv1.3 with cipher TLS_AES_256_GCM_SHA384 (256/256 bits) key-exchange X25519MLKEM768 server-signature ECDSA (prime256v1) server-digest SHA256 client-signature ML-DSA-65
postfix/smtp[35962]: 8CC64BA0: to=<john@external-domain.tld>, relay=mail-relay.my_domain.tld[45.123.89.67]:465, delay=0.37, delays=0/0/0.3/0.07, tls=secure, dsn=2.0.0, status=sent (250 2.0.0 Ok: queued as DC46F53B)
postfix/qmgr[43583]: 8CC64BA0: removed
```

The mail relay refused the forged sender with “Sender address rejected”, so `my_server` returned the message to its sender. The delivery failure notification went through the same mail relay, with an empty envelope sender, which is visible in the log with `from=<>`. Thanks to the `<>` line in `relay_senders`, the mail relay let it through as expected.
