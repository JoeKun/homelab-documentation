# /usr/local/etc/zshrc.d/postfix.zsh: shell conveniences for Postfix

# Postfix’s LDAP maps authenticate over ldapi with SASL EXTERNAL, so they are
# authorized by the uid of the process making the query. A lookup run by hand
# as root is evaluated against different access controls than the ones Postfix
# itself gets, and can fail or succeed misleadingly. Run those as postfix.
if [[ ${+commands[postmap]} -ne 0 ]]
then
    function postmap() {
        if [[ $(id -u) -eq 0 ]] && [[ "$*" == *ldap:* ]]
        then
            local quoted_arguments="${(j: :)${(q)@}}"
            su -m postfix -c "/usr/local/sbin/postmap ${quoted_arguments}"
        else
            command postmap "$@"
        fi
    }
fi

