#!/usr/bin/env bash

#
# debug-connectivity.sh
#
# Debug connectivity through AWS Private Link to Confluent Cloud. Ensures
# alignment of zones across customer and Confluent Accounts.
#
# Example:
#
#   % debug-connectivity.sh vpce-0123456789abcdef0 lkc-3gyjw-l63jl.us-west-2.aws.glb.confluent.cloud:9092 QVZ72AZWH4DRNOZT
#   API Secret (paste hidden; press enter):
#
#   OK    https://lkc-3gyjw-l63jl.us-west-2.aws.glb.confluent.cloud/kafka/v3/clusters/lkc-test
#   OK    lkc-3gyjw-l63jl.us-west-2.aws.glb.confluent.cloud:9092
#   OK    e-0cb9-usw2-az1-l63jl.us-west-2.aws.glb.confluent.cloud:9092
#   OK    e-24ab-usw2-az3-l63jl.us-west-2.aws.glb.confluent.cloud:9092
#   OK    e-1f75-usw2-az2-l63jl.us-west-2.aws.glb.confluent.cloud:9092
#   OK    e-1b28-usw2-az2-l63jl.us-west-2.aws.glb.confluent.cloud:9092
#   OK    e-25b1-usw2-az3-l63jl.us-west-2.aws.glb.confluent.cloud:9092
#   OK    e-0ebc-usw2-az1-l63jl.us-west-2.aws.glb.confluent.cloud:9092
#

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

aws 1>/dev/null 2>/dev/null
[[ $? == 127 ]] && echo "warning: please install 'aws'"

aws_ver=$(aws --version | cut -d' ' -f 1 | cut -d/ -f 2 | cut -d. -f 1)
[[ $aws_ver -lt 2 ]] && echo "warning: please install 'aws' v2"

curl 1>/dev/null 2>/dev/null
[[ $? == 127 ]] && echo "warning: please install 'curl'"

if [[ $# != 3 ]]; then
    echo "usage: $0 <vpc-endpoint> <bootstrap> <api-key>" 1>&2
    echo "" 1>&2
    echo "example: $0 vpce-0123456789abcdef0 lkc-3gyjw-l63jl.us-west-2.aws.glb.confluent.cloud:9092 QVZ72AZWH4DRNOZT"
    echo "api-secret input via prompt" 1>&2
    echo "" 1>&2
    exit 1
fi

endpoint=$1
bootstrap=$2
key=$3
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

# create map of zoneName to zoneId
# ie: {us-west-2a: usw2-az3, us-west-2b: usw2-az1, ...}
for nameId in $(aws ec2 describe-availability-zones \
    --query 'AvailabilityZones[*].[ZoneName, ZoneId]' \
    --output text); do
    name=$(echo "$nameId" | awk '{print $1}')
    id=$(echo "$nameId" | awk '{print $2}')
    zonemap[$id]=$name
done

# inspect endpoints on VPC Endpoints
for name in $(aws ec2 describe-vpc-endpoints \
    --vpc-endpoint-ids "$endpoint" \
    --query 'VpcEndpoints[*].DnsEntries[*].[DnsName]' \
    --output text); do
    zoneName=$(echo "$name" | sed -E -e 's/\..*/./' -e 's/^[^-]*-[^-]*-[^-]*-?([^.]*)?\./\1/')
    if [[ -z $zoneName ]]; then
        endpointmap["rr"]=$(dig +short "$name" | grep -v cloud | sort | xargs)
    else
        endpointmap[$zoneName]=$(dig +short "$name" | grep -v cloud | sort | xargs)
    fi
done

fmt="%-5s %s\n"

#
# verify the local DNS resolver configuration
#
# Private hosted zones are only answered by the Amazon-provided DNS server
# (Route 53 Resolver). A custom nameserver in /etc/resolv.conf that does not
# forward to it resolves the cluster's names to nothing or to public answers,
# which surfaces later as confusing CNAME / connectivity failures.
#

# print the IPv4 address at the base of a CIDR block plus two,
# ie: 10.0.0.0/16 -> 10.0.0.2 (the VPC's Amazon-provided DNS server)
cidr_plus_two() {
    local a b c d n
    IFS=. read -r a b c d <<< "${1%/*}"
    n=$(( (a << 24) + (b << 16) + (c << 8) + d + 2 ))
    printf '%d.%d.%d.%d' $(( (n >> 24) & 255 )) $(( (n >> 16) & 255 )) $(( (n >> 8) & 255 )) $(( n & 255 ))
}

resolvconf=${RESOLV_CONF:-/etc/resolv.conf}
nameservers=$(awk '$1 == "nameserver" {print $2}' "$resolvconf" 2>/dev/null | xargs)
# systemd-resolved points resolv.conf at a local stub; inspect its upstreams
if [[ $nameservers == "127.0.0.53" ]] && [[ -r /run/systemd/resolve/resolv.conf ]]; then
    resolvconf=/run/systemd/resolve/resolv.conf
    nameservers=$(awk '$1 == "nameserver" {print $2}' "$resolvconf" | xargs)
fi

vpc=$(aws ec2 describe-vpc-endpoints \
    --vpc-endpoint-ids "$endpoint" \
    --query 'VpcEndpoints[0].VpcId' \
    --output text 2>/dev/null)
vpccidr=$(aws ec2 describe-vpcs \
    --vpc-ids "$vpc" \
    --query 'Vpcs[0].CidrBlock' \
    --output text 2>/dev/null)
amazondns="169.254.169.253 fd00:ec2::253"
if [[ $vpccidr =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
    amazondns="$(cidr_plus_two "$vpccidr") $amazondns"
fi

customdns=""
for ns in ${nameservers// /$IFS}; do
    [[ " $amazondns " == *" $ns "* ]] || customdns="$customdns $ns"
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
    # Amazon-provided DNS is in use; any record problem is reported below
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
    printf "    %s uses nameserver(s) \"%s\", which is not the Amazon-provided DNS (\"%s\").\n" \
        "$resolvconf" \
        "$customdns" \
        "${amazondns// /\", \"}"
    printf "    Private hosted zone \"%s\" is only answered by the Amazon-provided DNS; use it in %s,\n" \
        "$privatezone" \
        "$resolvconf"
    printf "    or forward \"%s\" from your nameserver to a Route 53 Resolver inbound endpoint.\n" \
        "$privatezone"
    amzips=$(dig +short +time=2 +tries=1 @169.254.169.253 "$bootstraphost" 2>/dev/null | grep -Ev ".cloud|.com|;;" | sort | xargs)
    if [[ -n $amzips ]] && [[ $amzips == "${endpointmap[rr]}" ]]; then
        printf "    \"%s\" resolves correctly via 169.254.169.253 (\"%s\") but not via \"%s\" (\"%s\").\n" \
            "$bootstraphost" \
            "$amzips" \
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
httpsexpected="HTTP/.* 401"
httpsactual="$(echo "$httpsout" | grep HTTP/ | tr -d '\r')"
# shellcheck disable=SC2181
if [[ $? != 0 ]] || [[ ! "$httpsactual" =~ $httpsexpected ]]; then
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
        zoneId="rr"
        expectedIPs=${endpointmap[rr]}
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
        expectedIPs=${endpointmap[${zonemap[$zoneId]}]}
    fi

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
            printf "    \"*.%s\" should have a CNAME pointing to zone-less VPC Endpoint (resolves to \"%s\", but expected \"%s\")\n\n" \
                "${hz}" \
                "${ips}" \
                "${expectedIPs}"
        else
            printf "    \"*.%s.%s\" should have a CNAME pointing to zonal VPC Endpoint (resolves to \"%s\", but expected \"%s\")\n\n" \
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
