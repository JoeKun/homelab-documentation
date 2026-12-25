# Authenticating mail with DKIM and DMARC on FreeBSD

Anyone can send a message with your address in its `From` header, which is the sender people see in their mail client. Unless other mail servers can tell it apart from mail you really sent, they might deliver the forged message, or treat your own mail as suspicious.

This guide sets up two standards that help them tell the difference. With DKIM, your server signs the mail it sends, and other servers check the signature against a public key you publish in your DNS zone. With DMARC, you ask them to check that either SPF or DKIM confirms the domain in the `From` header, and you tell them what to do with a message when neither confirms it.

This is the tenth step of a multipart mail server setup series.

## Prerequisites

 - Rspamd on `my_server`, following [Spam filtering with Rspamd on FreeBSD](freebsd-spam-filtering-rspamd.md), including its second phase.
 - SPF records for every name your mail is sent from:
	 - `my_server` and `my_vps`, following [Outbound mail relay with Postfix on FreeBSD](freebsd-mail-relay-postfix.md#dns-records-for-the-mail-relay);
	 - `my_domain.tld`, and any other domain your users send from, following [Receiving and submitting mail with Postfix on FreeBSD](freebsd-receiving-and-submitting-mail-postfix.md#dns-records-for-receiving-and-submitting-mail);
	 - `srs.my_domain.tld`, following [Forwarding mail to external addresses with PostSRSd on FreeBSD](freebsd-mail-forwarding-postsrsd.md#dns-records-for-forwarding-mail).
 - An authoritative DNS server for your domains, following [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md).


## General approach for authenticating mail

**Rspamd signs outgoing mail.** Postfix already hands every message to Rspamd, so its configuration doesn’t change. Rspamd signs mail from your users and system mail from `my_server` with a private DKIM key, and other mail servers check the signature against the matching public key in your DNS zone. Unlike SPF, the signature still works after a message is forwarded.

**Each message is signed at most once.** Mail from outside and from your users goes through Rspamd twice, and in the second pass, all of it looks like it comes from this machine. Rspamd only signs in the first pass, when it can still tell them apart.

**DMARC starts by only watching.** The first policy you publish asks other servers for reports, and changes nothing about how they treat your mail. You only tighten it once the reports show that all of your mail passes.

**Nothing changes on `my_vps`.** It relays messages without altering them, so their signatures stay valid.


## Create a DKIM signing key

As you generate your new DKIM signing key, you need to make its private key available to Rspamd, and include its public key as a special DNS entry in the relevant zone file. Let’s first create the relevant directories to store all those keys.

```console
# mkdir /var/db/rspamd/dkim
# chown rspamd:rspamd /var/db/rspamd/dkim

# mkdir /var/named/var/db/namedb/primary/dkim-public-keys
```

Then generate a 2048-bit DKIM key for `my_domain.tld` with `rspamadm dkim_keygen`. Aside from creating the private key, that command outputs a DNS record with the public key, which you can redirect immediately to a file in the new `dkim-public-keys` directory for your DNS zones.

```console
# cd /var/db/rspamd/dkim
# rspamadm dkim_keygen -b 2048 -s dkim -d my_domain.tld -k my_domain.tld.dkim.key \
    > /var/named/var/db/namedb/primary/dkim-public-keys/my_domain.tld.dkim.public-key.zone-include
```

The option passed with `-s` is the key’s *selector*, a label that lets a domain have several keys at once. The command above uses `dkim` as the selector, but if another server already signs mail for your domain with that selector, choose a different label. Use it in place of `dkim` in the file names here too, and in the Rspamd configuration below.

Make sure the private key is only readable by Rspamd.

```console
# chown rspamd:rspamd my_domain.tld.dkim.key
# chmod 400 my_domain.tld.dkim.key
```

If you inspect the `my_domain.tld.dkim.public-key.zone-include` file created above in the `dkim-public-keys` directory for your DNS zones, you should see a DNS record similar to this.

```
dkim._domainkey IN TXT ( "v=DKIM1; k=rsa; "
	"p=MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA[…]"
	"[…]IDAQAB"
) ;
```

Repeat this for every other domain your users send mail from, such as `my_other_domain.xyz`.


## DNS records for DKIM and DMARC

### DKIM public keys

In the `my_domain.tld.zone` file, you should already have an SPF record that looks like this.

```
@                       IN      TXT     "v=spf1 a:mail-relay.my_domain.tld ~all"
```

Right below it, add the following include directive for the DKIM public key.

```
$INCLUDE primary/dkim-public-keys/my_domain.tld.dkim.public-key.zone-include;
```

### DMARC for the domain

In the same zone file, add a DMARC record.

```
_dmarc                  IN      TXT     "v=DMARC1; p=none; aspf=s; rua=mailto:postmaster@my_domain.tld"
```

 - `p=none` asks other servers not to treat failing mail any differently for now.
 - `aspf=s` sets the alignment mode for SPF to strict, which only lets SPF count when it passed for the exact domain in the `From` header. Forwarded mail passes SPF for `srs.my_domain.tld`, regardless of the sender, so without this setting, a forged message forwarded by your server would pass DMARC.
 - `rua` is where other mail servers send their daily aggregate reports summarizing how email from your domain passed or failed SPF, DKIM, and DMARC checks. Use an address in the same domain that delivers to a mailbox on `my_server`, instead of forwarding to an external address. Other providers may refuse forwarded reports; Gmail even does so with the ones Google sends.

Your other domains need both records too, each with its own key and its own reporting address.

### DMARC for `my_server`

`my_server` is configured to accept mail from outside for your domain, but it sends its mail through a mail relay, `my_vps`. This combination requires a dedicated DMARC record for `my_server`, with the alignment mode for SPF set to relaxed.

```
_dmarc.my_server        IN      TXT     "v=DMARC1; p=none; aspf=r; rua=mailto:postmaster@my_domain.tld"
```

This is relevant for bounces originating from `my_server`. Indeed, when `my_server` returns a message to its sender, that bounce comes from `MAILER-DAEMON@my_server.my_domain.tld`, isn’t signed, and passes SPF for `my_vps.my_domain.tld`, the server that delivers it. The two names don’t match exactly, so the bounce would fail with the alignment mode for SPF set to strict (`aspf=s`). However, setting it to relaxed (`aspf=r`) leads to any two names within the same domain being accepted.

### System mail from other machines

Mail from `root` on `my_vps`, or on any other server you have, isn’t signed, so it relies on SPF alone. In the `aliases` file on those machines, send `root`’s mail straight to an external address, or to a mailbox on `my_server`, such as `amy@my_domain.tld`. Don’t use an address that `my_server` forwards elsewhere, such as `john@my_domain.tld`: forwarding rewrites the sender under `srs.my_domain.tld`, so the message would fail DMARC. These machines don’t need a DMARC record of their own like `my_server` does, since they don’t accept mail from outside, and their bounces only go to you.

### Reload zones and check records

Reload the zones, as shown in [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md), then check that the records are visible, starting with the DKIM public key.

```console
# dig +short TXT dkim._domainkey.my_domain.tld
"v=DKIM1; k=rsa; " "p=MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA[…]" "[…]IDAQAB"
```

Then check the DMARC records as well.

```console
# dig +short TXT _dmarc.my_domain.tld
"v=DMARC1; p=none; aspf=s; rua=mailto:postmaster@my_domain.tld"

# dig +short TXT _dmarc.my_server.my_domain.tld
"v=DMARC1; p=none; aspf=r; rua=mailto:postmaster@my_domain.tld"
```


## Configure Rspamd

Link two more [configuration fragments](rspamd/usr/local/etc/rspamd/local.d) into Rspamd’s `local.d` directory.

```console
# cd /usr/local/etc/rspamd/local.d
# for file_name in dkim_signing.conf settings.conf; \
  do \
      ln -s ../../../../../homelab-documentation/freebsd-server/rspamd/usr/local/etc/rspamd/local.d/${file_name}; \
  done
```

In [`dkim_signing.conf`](rspamd/usr/local/etc/rspamd/local.d/dkim_signing.conf), Rspamd is told where to find each domain’s key. By default, it signs mail from authenticated users and from this machine, with the key of the domain in the `From` header. Mail from a host name, such as `root@my_server.my_domain.tld`, is signed with the key for `my_domain.tld`.

```
path = "/var/db/rspamd/dkim/$domain.$selector.key";
selector = "dkim";
```

In [`settings.conf`](rspamd/usr/local/etc/rspamd/local.d/settings.conf), a rule turns signing off in the second pass, whose messages all have an `X-Original-To` header.

```
no_dkim_signing_in_second_pass {
    priority = "high";
    header = {
        "X-Original-To" = true;
    }
    apply {
        symbols_disabled = ["DKIM_SIGNED"];
    }
}
```

Without it, your users’ mail would be signed twice. Worse, an outside message with a forged `From` address in your domain could be signed as if it were genuine.

Another rule refuses mail from outside that claims to be from `my_server` itself.

```
refuse_forged_system_mail {
    from_mime = "@my_server.my_domain.tld";
    apply {
        # For a DMARC policy of p=none.
        DMARC_POLICY_SOFTFAIL = 30.0;
        # For a DMARC policy of p=quarantine.
        DMARC_POLICY_QUARANTINE = 30.0;
    }
}
```

With `my_server`’s dedicated DMARC record setting the alignment mode for SPF to relaxed (with `aspf=r`), such a message would pass DMARC once forwarded. But DMARC checks still fail for such forged system mail when it first arrives, and this rule makes that failure alone enough to refuse it. Rspamd doesn’t check DMARC for mail from this machine, so genuine system mail isn’t affected.

Manually edit `settings.conf` to replace the server host name in the `from_mime` key with your own. [^1]

[^1]: For such private edits to configuration files used from the `homelab-documentation` repository with a symbolic link, please consider following the recommended approach for [private configuration tweaks on a dedicated branch](freebsd-private-configuration-tweaks.md#create-a-machine-specific-branch).

Check the configuration, then restart Rspamd.

```console
# service rspamd configtest
# service rspamd restart
```


## Confirm correct behavior

### Mail from users is signed once

From Amy’s account, send a message to an external account, such as `john@external-domain.tld`. In the headers of the message John receives, SPF, DKIM and DMARC should all pass, and there should be a single `DKIM-Signature` header.

```
Authentication-Results: mx1.external-domain.tld;
       dkim=pass header.i=@my_domain.tld header.s=dkim header.b="AbCdEfGh";
       spf=pass (external-domain.tld: domain of amy@my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom=amy@my_domain.tld;
       dmarc=pass (p=NONE sp=NONE dis=NONE) header.from=my_domain.tld
[…]
DKIM-Signature: v=1; a=rsa-sha256; c=relaxed/relaxed; d=my_domain.tld;
	s=dkim; t=[…];
	h=[…];
	bh=[…];
	b=AbCdEfGh[…]
```

### System mail is signed

On `my_server`, send a message to `root`.

```console
# echo "System mail test" | mail -s "System mail test" root
```

At the external address from the `aliases` file, DKIM and DMARC should pass too, with a signature from `my_domain.tld`, even though the message comes from `root@my_server.my_domain.tld`.

```
Authentication-Results: mx1.external-domain.tld;
       dkim=pass header.i=@my_domain.tld header.s=dkim header.b=AbCdEfGh;
       spf=pass (external-domain.tld: domain of srs0=abcd=kj=my_server.my_domain.tld=root@srs.my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom="SRS0=AbCd=KJ=my_server.my_domain.tld=root@srs.my_domain.tld";
       dmarc=pass (p=NONE sp=NONE dis=NONE) header.from=my_server.my_domain.tld
[…]
DKIM-Signature: v=1; a=rsa-sha256; c=relaxed/relaxed; d=my_domain.tld; s=dkim;
	t=[…];
	h=[…];
	bh=[…];
	b=AbCdEfGh[…]
```

### Bounces from `my_server` pass DMARC

On `my_server`, send a message with your own external address as both its sender and its recipient. The mail relay [refuses senders outside your own domains](freebsd-mail-relay-postfix.md#the-mail-relay-refuses-other-senders), so `my_server` returns the message with a bounce.

```console
# printf 'From: john@external-domain.tld\nTo: john@external-domain.tld\nSubject: Bounce test\n\nBounce test\n' \
    | sendmail -f john@external-domain.tld john@external-domain.tld
```

The bounce may land in your spam folder. It isn’t signed, but SPF passes for `my_vps.my_domain.tld`, and DMARC passes thanks to `my_server`’s own record.

```
Authentication-Results: mx1.external-domain.tld;
       spf=pass (external-domain.tld: domain of postmaster@my_vps.my_domain.tld designates 45.123.89.67 as permitted sender) smtp.helo=my_vps.my_domain.tld;
       dmarc=pass (p=NONE sp=NONE dis=NONE) header.from=my_server.my_domain.tld
```

### Forged mail isn’t signed

From `my_vps`, which `my_server` treats like any other outside server, send a message that claims to be from Amy to `john@my_domain.tld`, whose mail forwards to `john@external-domain.tld`.

```console
# printf 'From: amy@my_domain.tld\nTo: john@my_domain.tld\nSubject: Forged sender test\n\nForged sender test\n' \
    | sendmail -f root@my_vps.my_domain.tld john@my_domain.tld
```

It may take several minutes to arrive if Rspamd greylists it, and it may land in John’s spam folder. Its headers should show no `DKIM-Signature` from `my_domain.tld`, and DMARC should fail, even though SPF passes for `srs.my_domain.tld`.

```
Authentication-Results: mx1.external-domain.tld;
       spf=pass (external-domain.tld: domain of srs0=abcd=kj=my_vps.my_domain.tld=root@srs.my_domain.tld designates 45.123.89.67 as permitted sender) smtp.mailfrom="SRS0=AbCd=KJ=my_vps.my_domain.tld=root@srs.my_domain.tld";
       dmarc=fail (p=NONE sp=NONE dis=NONE) header.from=my_domain.tld
```

### Forged system mail is refused

From `my_vps` again, send a message that claims to be from `root` on `my_server`, with your own external address as its envelope sender.

```console
# printf 'From: root@my_server.my_domain.tld\nTo: john@my_domain.tld\nSubject: Forged system mail test\n\nForged system mail test\n' \
    | sendmail -f john@external-domain.tld john@my_domain.tld
```

In `/var/log/maillog` on `my_vps`, you should see `my_server` refuse the message, and a bounce should reach your external address, possibly in its spam folder.

```
postfix/smtp[33751]: A3B542EA8: to=<john@my_domain.tld>, relay=mx0.my_domain.tld[89.67.45.123]:25, delay=1.9, delays=0.02/0.01/0.92/0.94, tls=may, dsn=5.7.1, status=bounced (host mx0.my_domain.tld[89.67.45.123] said: 554 5.7.1 Spam message rejected (in reply to end of DATA command))
postfix/bounce[34374]: A3B542EA8: sender non-delivery notification: 891762A7C
```

On `my_server`, `/var/log/rspamd/rspamd.log` should show that the message was rejected because of its DMARC failure, which scored 30 points.

```
#8722(rspamd_proxy) <95f399>; proxy; rspamd_task_write_log: id: <[date_time].A3B542EA8@my_vps.my_domain.tld>, qid: <AAC4940AA>, ip: 45.123.89.67, from: <john@external-domain.tld>, (default: T (reject): [30.90/15.00] [DMARC_POLICY_SOFTFAIL(30.00){my_server.my_domain.tld : No valid SPF, No valid DKIM;none;},[…]]), […], settings_id: refuse_forged_system_mail
```


## Tighten the DMARC policy

Over the next few weeks, the large mail providers send a daily report to the address in `rua`, as a compressed XML file. Each one lists the addresses that sent mail claiming to be from your domain, and whether it passed. Your own mail should all come from the address of `my_vps`, and pass. Forged mail that `my_server` forwards also comes from that address, and fails, including the message from the test above.

Once your own mail passes, ask other servers to treat mail that fails as spam, by changing `p=none` to `p=quarantine` in all of your DMARC records.

```
_dmarc                  IN      TXT     "v=DMARC1; p=quarantine; aspf=s; rua=mailto:postmaster@my_domain.tld"
_dmarc.my_server        IN      TXT     "v=DMARC1; p=quarantine; aspf=r; rua=mailto:postmaster@my_domain.tld"
```

There’s also a stricter `p=reject`, but it’s a poor fit for a domain people write from. Many mailing lists alter the messages they pass along, which breaks their signature, so your users’ messages to such a list could be refused by the servers of its other members.

And with that, other mail servers can tell your mail apart from mail that only claims to be yours.
