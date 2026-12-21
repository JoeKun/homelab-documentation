# /usr/local/etc/rspamd/local.d/options.inc: DNS resolver for rspamd only

dns {
    # Ask the local named, since blocklists refuse queries from shared resolvers.
    nameserver = ["127.0.0.1"];
}
