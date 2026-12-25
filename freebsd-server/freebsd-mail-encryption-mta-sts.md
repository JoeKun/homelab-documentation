# Requiring encryption for incoming mail with MTA-STS on FreeBSD

Other mail servers encrypt the messages they send you whenever your server offers it, but most of them don’t insist. Someone able to tamper with the connection can hide that offer, or answer in place of your server with a certificate of their own, and then read your mail.

This guide sets up MTA-STS, a standard that lets you publish a policy asking other mail servers to only deliver your mail over an encrypted connection, to a server with a valid certificate. It also sets up TLS reporting, so that they tell you when that fails.

This is the eleventh step of a multipart mail server setup series.

## Prerequisites

 - A server receiving mail for your domains, along with their `MX` records, following [Receiving and submitting mail with Postfix on FreeBSD](freebsd-receiving-and-submitting-mail-postfix.md#dns-records-for-receiving-and-submitting-mail).
 - `nginx` on `my_server`, following [Web server with `nginx` and PHP on FreeBSD](freebsd-web-server-nginx-php.md).
 - A wildcard certificate that covers all of your mail domains, following [SSL/TLS certificates with Let’s Encrypt on FreeBSD](freebsd-ssl-tls-lets-encrypt.md#obtain-your-initial-wildcard-ssltls-certificate-with-certbot).
 - An authoritative DNS server for your domains, following [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md).
 - The `curl` command-line utility, following [Useful command-line tools for FreeBSD](freebsd-command-line-tools.md).


## General approach for requiring encryption

**The policy is a small text file on your web server.** Other mail servers fetch it over HTTPS, at a fixed address under `mta-sts.my_domain.tld`. A DNS record tells them that the policy exists, and when it changes.

**Each domain has its own policy.** It only lists the servers in that domain’s `MX` records. A single virtual host serves all of the policies, so adding a domain only takes one more policy file and its DNS records.

**The policy starts by only testing.** At first, other servers report problems, but still deliver your mail. You only make encryption mandatory once the reports show no failures.

**Postfix doesn’t change.** It already offers encryption on port 25, with your wildcard certificate.


## Check the certificate of the mail server

With MTA-STS, the certificate Postfix presents on port 25 must be valid for every name in your `MX` records. Check it from `my_vps`, which connects like any other outside server.

```console
# openssl s_client -connect mx0.my_domain.tld:25 -starttls smtp \
    -verify_hostname mx0.my_domain.tld -verify_return_error -brief < /dev/null
[…]
Verification: OK
Verified peername: *.my_domain.tld
[…]
```

If your other domains use a different name, such as `mx0.my_other_domain.xyz`, repeat this check with each one.


## Publish the policies with `nginx`

Copy [the sample policy](mta-sts/sample-policy/mta-sts.txt) into a directory named after the host that serves it.

```console
# mkdir -p /usr/local/www/mta-sts.my_domain.tld/.well-known
# cd /usr/local/www/mta-sts.my_domain.tld/.well-known
# cp -v /homelab-documentation/freebsd-server/mta-sts/sample-policy/mta-sts.txt .
```

Manually edit it to replace the name after `mx` with the one in the domain’s `MX` record.

```
version: STSv1
mode: testing
mx: mx0.my_domain.tld
max_age: 604800
```

 - `mode: testing` asks other servers to report problems, but to deliver your mail anyway.
 - `mx` is the server allowed to receive mail for this domain. If the domain has several `MX` records, add one `mx` line for each.
 - `max_age` is how long other servers may remember the policy, in seconds. The sample policy sets it to one week.

Repeat this for each of your other domains, such as `my_other_domain.xyz`, whose policy goes under `/usr/local/www/mta-sts.my_other_domain.xyz`.

Then link [the virtual host](mta-sts/usr/local/etc/nginx/sites-enabled/mta-sts.conf) that serves all of the policies.

```console
# cd /usr/local/etc/nginx/sites-enabled
# ln -s ../../../../../homelab-documentation/freebsd-server/mta-sts/usr/local/etc/nginx/sites-enabled/mta-sts.conf
```

It answers for the `mta-sts` name in any of your domains, and finds the right directory from the name requested.

```
    server_name  mta-sts.*;
    […]
    root /usr/local/www/$host;
```

Check the configuration and reload `nginx`.

```console
# nginx -t
# service nginx reload
```


## DNS records for MTA-STS and TLS reporting

Add these records to the `my_domain.tld.zone` file.

```
mta-sts                 IN      CNAME   my_server
_mta-sts                IN      TXT     "v=STSv1; id=2026122401"
_smtp._tls              IN      TXT     "v=TLSRPTv1; rua=mailto:postmaster@my_domain.tld"
```

 - `mta-sts` is the name other servers fetch the policy from.
 - `_mta-sts` announces the policy. They fetch it again when the `id` changes, so change it every time you edit the policy. It can only contain letters and digits; a date followed by a revision number, as in the zone’s serial number, works well.
 - `_smtp._tls` is where they send their reports. As with DMARC reports, use an address that delivers to a mailbox on `my_server`, instead of forwarding to an external address, since other providers may refuse forwarded reports.

Add the same records to the zone files of your other domains, such as `my_other_domain.xyz`, with the full name of your server, including the trailing period.

```
mta-sts                 IN      CNAME   my_server.my_domain.tld.
_mta-sts                IN      TXT     "v=STSv1; id=2026122401"
_smtp._tls              IN      TXT     "v=TLSRPTv1; rua=mailto:postmaster@my_other_domain.xyz"
```

Then reload the zones, as shown in [Authoritative DNS server with BIND on FreeBSD](freebsd-dns-bind.md#considerations-for-dynamic-updates).


## Confirm correct behavior

### The policy and its records are visible

Check the DNS records.

```console
# dig +short TXT _mta-sts.my_domain.tld
"v=STSv1; id=2026122401"

# dig +short TXT _smtp._tls.my_domain.tld
"v=TLSRPTv1; rua=mailto:postmaster@my_domain.tld"
```

Then fetch the policy, which also checks the certificate of the web server.

```console
# curl -i https://mta-sts.my_domain.tld/.well-known/mta-sts.txt
HTTP/2 200
[…]
content-type: text/plain
[…]

version: STSv1
mode: testing
mx: mx0.my_domain.tld
max_age: 604800
```

The status must be `200`, and the content type `text/plain`. Other mail servers ignore the policy with any other status, including redirects.

Repeat these checks for each of your other domains.

### Other mail servers send reports

From a Gmail account, send a message to `amy@my_domain.tld`. Within a day or two, Google should send a report to the address in `rua`, as a compressed JSON file. It should show the policy it found, along with at least one successful session and no failures.

TODO: add a sample from a real report.


## Make encryption mandatory

Once you’ve received reports for a week or two without any failures for a domain, edit its policy to enforce it, and let other servers remember it for longer, such as 30 days.

```
version: STSv1
mode: enforce
mx: mx0.my_domain.tld
max_age: 2592000
```

Then change `id` in the domain’s `_mta-sts` record, and reload the zones. Each domain has its own policy, so you can do this for one domain at a time.

From then on, servers that support MTA-STS don’t deliver your mail if the certificate on port 25 expires, or if your `MX` records point at a server that isn’t in the policy. Before you change your `MX` records, check that the new server has a valid certificate, add that server to the policy, change `id`, and wait a day for the old DNS record to expire everywhere.

And with that, mail servers that support MTA-STS only deliver your mail over an encrypted connection to your own server.
