# privatelink/azure

* The [terraform](./terraform) directory contains a method to setup an Azure
Private Link with Confluent Cloud.

* The [debug-connectivity.sh](./debug-connectivity.sh) script checks DNS
resolution and connectivity to each private endpoint. It also checks that the
host resolves the cluster's private DNS zone through the Azure-provided DNS
(`168.63.129.16`), and flags a custom DNS server that does not forward to it.
