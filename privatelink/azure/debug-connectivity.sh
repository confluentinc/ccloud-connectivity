#!/usr/bin/env bash

#
# debug-connectivity.sh
#
# Debug connectivity through Azure Private Link to Confluent Cloud. Ensures
# alignment of zones across customer and Confluent Accounts.
#
# Example:
#
#   % debug-connectivity.sh lkc-8wy7j0-4kxnm.centralus.azure.glb.devel.cpdev.cloud:9092 QVZ72AZWH4DRNOZT my-resource-group private-endpoint-1 private-endpoint-2 private-endpoint-3
#   API Secret (paste hidden; press enter):
#
#   OK    https://lkc-8wy7j0-4kxnm.centralus.azure.glb.devel.cpdev.cloud/kafka/v3/clusters/lkc-test
#   OK    lkc-8wy7j0-4kxnm.centralus.azure.glb.devel.cpdev.cloud:9092
#   OK    e-0011-az1-4kxnm.centralus.azure.glb.devel.cpdev.cloud:9092
#   OK    e-0013-az3-4kxnm.centralus.azure.glb.devel.cpdev.cloud:9092
#   OK    e-0015-az2-4kxnm.centralus.azure.glb.devel.cpdev.cloud:9092
#   OK    e-0016-az2-4kxnm.centralus.azure.glb.devel.cpdev.cloud:9092
#   OK    e-0014-az3-4kxnm.centralus.azure.glb.devel.cpdev.cloud:9092
#   OK    e-0012-az1-4kxnm.centralus.azure.glb.devel.cpdev.cloud:9092

# Check for kafkacat or kcat, prefer kcat if available
KAFKACAT_BIN=""
if which kcat >/dev/null 2>&1; then
    KAFKACAT_BIN="kcat"
elif which kafkacat >/dev/null 2>&1; then
    KAFKACAT_BIN="kafkacat"
else
    echo "warning: please install 'kcat' or 'kafkacat'"
fi

dig 1>/dev/null 2>/dev/null
[[ $? == 127 ]] && echo "warning: please install 'dig'"

openssl version 1>/dev/null 2>/dev/null
[[ $? == 127 ]] && echo "warning: please install 'openssl'"

az 1>/dev/null 2>/dev/null
[[ $? == 127 ]] && echo "warning: please install 'azure-cli'"

curl 1>/dev/null 2>/dev/null
[[ $? == 127 ]] && echo "warning: please install 'curl'"

if [[ $# -lt 4 ]]; then
    echo "usage: $0 <bootstrap> <api-key> <resource-group> <vnet-endpoint(s)..>" 1>&2
    echo "" 1>&2
    echo "example: $0 lkc-8wy7j0-4kxnm.centralus.azure.glb.devel.cpdev.cloud:9092 QVZ72AZWH4DRNOZT my-resource-group private-endpoint-1 private-endpoint-2 private-endpoint-3"
    echo "api-secret input via prompt" 1>&2
    echo "" 1>&2
    exit 1
fi

bootstrap=$1
key=$2
resourceGroup=$3

#           lkc-py7g5-4ny6k.us-west-2.aws.glb.confluent.cloud:9092
# yields              4ny6k.us-west-2.aws.confluent.cloud
hz=$(echo "$bootstrap" | sed -E -e 's/^[^-]*-[^-]*-([^-]*-?[^.]*\.[^:]*):.*/\1/' -e 's/\.glb//')

if ! [[ $bootstrap =~ : ]]; then
    echo "error: bootstrap missing port ($bootstrap, no :9092 for example)" 1>&2
    exit 1
fi

declare -A zonemap
declare -A endpointmap

printf 'API Secret (paste hidden; press enter): '
stty -echo; trap 'stty echo' EXIT
read -r secret
printf '\n'
stty echo; trap - EXIT

echo

IFS='
'

# create map of zoneId to zoneName
# ie: {az1: 1, az2: 2, az3: 3, ...}

# create map of zoneName to IP
# ie: {rr: 10.0.0.2 10.0.0.3 10.0.0.4, 1: 10.0.0.2, 2: 10.0.0.3, 3: 10.0.0.4, ...}

declare allzonerecord
for endpoint in "${@:4}"; do
    nicId=$(az network private-endpoint show \
    --name "$endpoint" --resource-group "$resourceGroup" \
    --query 'networkInterfaces[0].id' | xargs echo)
    ip=$(az network nic show --ids "$nicId" \
    --query 'ipConfigurations[0].privateIPAddress' | xargs echo)

    zoneName=$(echo "$endpoint" | sed -E -e 's/^[^-]*-[^-]*-([^.]*)$/\1/')
    zoneId="az$zoneName"
    zonemap[$zoneId]=$zoneName
    endpointmap[$zoneName]=$ip

    allzonerecord+=("$ip")
done

endpointmap["rr"]=$(sort <<<"${allzonerecord[*]}" | xargs)

fmt="%-5s %s\n"

#
# verify the local DNS resolver configuration
#
# Private DNS zones are only answered by the Azure-provided DNS
# (168.63.129.16). A custom DNS server (in /etc/resolv.conf or on the VNET)
# that does not forward to it resolves the cluster's names to nothing or to
# public answers, which surfaces later as confusing CNAME / connectivity
# failures.
#

resolvconf=${RESOLV_CONF:-/etc/resolv.conf}
nameservers=$(awk '$1 == "nameserver" {print $2}' "$resolvconf" 2>/dev/null | xargs)
# systemd-resolved points resolv.conf at a local stub; inspect its upstreams
if [[ $nameservers == "127.0.0.53" ]] && [[ -r /run/systemd/resolve/resolv.conf ]]; then
    resolvconf=/run/systemd/resolve/resolv.conf
    nameservers=$(awk '$1 == "nameserver" {print $2}' "$resolvconf" | xargs)
fi

azuredns="168.63.129.16"

customdns=""
for ns in ${nameservers// /$IFS}; do
    [[ " $azuredns " == *" $ns "* ]] || customdns="$customdns $ns"
done
customdns=${customdns# }

bootstraphost=${bootstrap%%:*}
# private DNS zone, computed as in terraform/privatelink.tf (local.hosted_zone):
#   lkc-abc-xyz.us-west-2.aws.glb.confluent.cloud -> xyz.us-west-2.aws.confluent.cloud
#   lkc-abc.xyz.us-west-2.aws.confluent.cloud     -> xyz.us-west-2.aws.confluent.cloud
if [[ $bootstraphost == *.glb.* ]]; then
    bootstraplabel=${bootstraphost%%.*}
    privatezone="${bootstraplabel##*-}.${bootstraphost#*.}"
    privatezone=${privatezone//glb./}
else
    privatezone=${bootstraphost#*.}
fi
sysips=$(dig +short "$bootstraphost" | grep -Ev ".cloud|.com|;;" | sort | xargs)

if [[ -z $nameservers ]]; then
    # shellcheck disable=SC2059
    printf "$fmt" "WARN" "dns resolver"
    printf "    no nameserver found in %s; unable to verify DNS configuration\n\n" "$resolvconf"
elif [[ -n ${endpointmap[rr]} ]] && [[ $sysips == "${endpointmap[rr]}" ]]; then
    # resolution is correct, whichever resolver is in use
    # shellcheck disable=SC2059
    printf "$fmt" "OK" "dns resolver ($nameservers)"
elif [[ -z $customdns ]]; then
    # Azure-provided DNS is in use; any record problem is reported below
    # shellcheck disable=SC2059
    printf "$fmt" "OK" "dns resolver ($nameservers)"
else
    if [[ -n ${endpointmap[rr]} ]]; then
        # shellcheck disable=SC2059
        printf "$fmt" "FAIL" "dns resolver ($nameservers)"
    else
        # shellcheck disable=SC2059
        printf "$fmt" "WARN" "dns resolver ($nameservers)"
    fi
    printf "    %s uses nameserver(s) \"%s\", which is not the Azure-provided DNS (\"%s\").\n" \
        "$resolvconf" \
        "$customdns" \
        "$azuredns"
    printf "    Private DNS zone \"%s\" is only answered by the Azure-provided DNS; use it (VNET DNS servers: Default),\n" \
        "$privatezone"
    printf "    or forward \"%s\" from your DNS server to %s or to an Azure DNS Private Resolver inbound endpoint.\n" \
        "$privatezone" \
        "$azuredns"
    providerips=$(dig +short +time=2 +tries=1 @"$azuredns" "$bootstraphost" 2>/dev/null | grep -Ev ".cloud|.com|;;" | sort | xargs)
    if [[ -n $providerips ]] && [[ $providerips == "${endpointmap[rr]}" ]]; then
        printf "    \"%s\" resolves correctly via %s (\"%s\") but not via \"%s\" (\"%s\").\n" \
            "$bootstraphost" \
            "$azuredns" \
            "$providerips" \
            "$customdns" \
            "$sysips"
    fi
    printf "\n"
fi

#
# verify https path is functional
#

# shellcheck disable=SC2001
httpsname="https://$(echo "$bootstrap" | sed -e 's/:.*//')/kafka/v3/clusters/lkc-test"
httpsout=$(curl --silent --include --max-time 15 "$httpsname")
httpsexpected="HTTP/1.1 401 Unauthorized"
httpsactual="$(echo "$httpsout" | grep HTTP/ | tr -d '\r')"
# shellcheck disable=SC2181
if [[ $? != 0 ]] || [[ "$httpsactual" != "$httpsexpected" ]]; then
    # shellcheck disable=SC2059
    printf "$fmt" "FAIL" "$httpsname"
    printf "    unexpected output from https endpoint (received \"%s\", expected \"%s\")\n\n" "$httpsactual" "$httpsexpected"
else
    # shellcheck disable=SC2059
    printf "$fmt" "OK" "$httpsname"
fi

#
# verify kafka bootstrap/broker paths are functional
#

kcatout=$($KAFKACAT_BIN \
    -X security.protocol=SASL_SSL \
    -X "sasl.username=$key" \
    -X "sasl.password=$secret" \
    -X sasl.mechanisms=PLAIN \
    -X api.version.request=true \
    -b "$bootstrap" \
    -L)
kcatrc=$?
brokers=$(echo "$kcatout" | grep ' at ' | sed -e 's/.* at //' -e 's/ .*//' | tr -d '\r')

if (( kcatrc != 0 )); then
    echo "error: $KAFKACAT_BIN exited non-zero $kcatrc" 1>&2
    echo ""
    echo "$kcatout"
    exit 1
fi

nendpoints=0
for namePort in $bootstrap $brokers; do
    nendpoints=$(( nendpoints + 1 ))
    if [[ $namePort == "$bootstrap" ]]; then
        zoneName="rr"
    else
        # if namePort does not contain "glb" as the third domain (from top),
        # fuse bottom three domains by replacing two dots with dashes to
        # determine normalizedNamePort.
        if [[ $(echo "$namePort" | awk -F. '{print $(NF-2)}') == "glb" ]]; then
          normalizedNamePort=${namePort}
        else
          normalizedNamePort=$(echo "$namePort" | sed -E -e 's/\./-/' -e 's/\./-/')
        fi

        zoneId=$(echo "$normalizedNamePort" | sed -E -e 's/\..*/./' -e 's/^(lkc-[^-][^-]*|e)-[^-][^-]*-([^.][^.]*)-[^-][^-]*$/\2/')
        if [[ -z $zoneId ]]; then
            echo "error: unable to find zone id from broker name"
            exit 1
        fi
        zoneName=${zonemap[$zoneId]}
    fi

    expectedIPs=${endpointmap[$zoneName]}
    name=$(echo "$namePort" | awk -F: '{print $1}')

    ips=$(dig +short "$name" | grep -Ev ".cloud|.com" | sort | xargs)
    if [[ "${expectedIPs}" == "${ips}" ]]; then
        connectivity=$(openssl s_client -connect "$namePort" -servername "$name" </dev/null 2>/dev/null | grep -E 'BEGIN CERTIFICATE|Verify return code' | xargs)
        expectedConnectivity="-----BEGIN CERTIFICATE----- Verify return code: 0 (ok)"
        if [[ $connectivity == "$expectedConnectivity" ]]; then
            # shellcheck disable=SC2059
            printf "$fmt" "OK" "$namePort"
        else
            # shellcheck disable=SC2059
            printf "$fmt" "FAIL" "$namePort"
            printf "    unable to connect, firewall/security group? (received \"%s\", expected \"%s\")\n\n" "$connectivity" "$expectedConnectivity"
        fi
    else
        # shellcheck disable=SC2059
        printf "$fmt" "FAIL" "$namePort"
        if [[ $zoneId == "rr" ]]; then
            printf "    \"*.%s\" should have a CNAME pointing to zone-less VNET Endpoint (resolves to \"%s\", but expected \"%s\")\n\n" \
                "${hz}" \
                "${ips}" \
                "${expectedIPs}"
        else
            printf "    \"*.%s.%s\" should have a CNAME pointing to zonal VNET Endpoint (resolves to \"%s\", but expected \"%s\")\n\n" \
                "${zoneId}" \
                "${hz}" \
                "${ips}" \
                "${expectedIPs}"
        fi
    fi
done

if (( nendpoints <= 1 )); then
    echo "error: expected more than 1 endpoint to be tested; missing brokers?" 1>&2
    exit 1
fi
