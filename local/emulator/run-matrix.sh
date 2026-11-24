#!/usr/bin/env bash
# Run the AEGIS-020b operation matrix against a running emulator.
#
# Prints a `###` line naming each operation and, beneath it, the probe's raw
# JSON reply, then a `  ->` line carrying the id the next call needs. The calls
# are sequential because each create needs an id from the one before it: this is
# the dependency order an OpenTofu plan produces, so a refusal here predicts
# where a provider apply will stall.
#
# Usage, from any directory:
#   bash local/emulator/run-matrix.sh > matrix.out 2>&1
# Requires a running emulator (make emulator-up) and python3.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROBE=(python3 "${HERE}/aws-probe.py")

step() { printf '\n### %s\n' "$*"; }

# call prints the raw reply and leaves it in REPLY, plus the chosen id in ID.
call() {
  REPLY=$("${PROBE[@]}" "$@")
  printf '%s\n' "$REPLY"
}

# pull ID out of the reply already printed: first value of the named XML tag.
idof() { printf '%s' "$REPLY" | grep -o "<$1>[^<]*" | sed "s/<$1>//" | head -1; }

step 'sts GetCallerIdentity (signed)'
call sts GetCallerIdentity

step 'ec2 CreateVpc 10.20.0.0/16'
call ec2 CreateVpc --param CidrBlock=10.20.0.0/16
VPC=$(idof vpcId)
printf '  -> vpcId=%s\n' "$VPC"

step "ec2 CreateSubnet public 10.20.0.0/20 in $VPC"
call ec2 CreateSubnet --param "VpcId=$VPC" --param CidrBlock=10.20.0.0/20 --param AvailabilityZone=us-east-1a
PUB=$(idof subnetId)
printf '  -> subnetId=%s\n' "$PUB"

step "ec2 CreateSubnet private 10.20.32.0/20 in $VPC"
call ec2 CreateSubnet --param "VpcId=$VPC" --param CidrBlock=10.20.32.0/20 --param AvailabilityZone=us-east-1b
PRIV=$(idof subnetId)
printf '  -> subnetId=%s\n' "$PRIV"

step 'ec2 CreateInternetGateway'
call ec2 CreateInternetGateway
IGW=$(idof internetGatewayId)
printf '  -> internetGatewayId=%s\n' "$IGW"

step 'ec2 AttachInternetGateway'
call ec2 AttachInternetGateway --param "InternetGatewayId=$IGW" --param "VpcId=$VPC"

step 'ec2 CreateRouteTable'
call ec2 CreateRouteTable --param "VpcId=$VPC"
RTB=$(idof routeTableId)
printf '  -> routeTableId=%s\n' "$RTB"

step 'ec2 CreateRoute 0.0.0.0/0 -> igw'
call ec2 CreateRoute --param "RouteTableId=$RTB" --param DestinationCidrBlock=0.0.0.0/0 --param "GatewayId=$IGW"

step 'ec2 AssociateRouteTable'
call ec2 AssociateRouteTable --param "RouteTableId=$RTB" --param "SubnetId=$PUB"

step 'ec2 DescribeVpcs (no filter)'
call ec2 DescribeVpcs

step "ec2 DescribeVpcs Filter vpc-id=$VPC"
call ec2 DescribeVpcs --param Filter.1.Name=vpc-id --param "Filter.1.Value.1=$VPC"

step "ec2 DescribeVpcs VpcId=$VPC (id parameter, not filter)"
call ec2 DescribeVpcs --param "VpcId=$VPC"

step 'ec2 DescribeSubnets (no filter)'
call ec2 DescribeSubnets

step "ec2 DescribeSubnets Filter subnet-id=$PRIV"
call ec2 DescribeSubnets --param Filter.1.Name=subnet-id --param "Filter.1.Value.1=$PRIV"

step "ec2 DescribeSubnets SubnetId=$PRIV (id parameter, not filter)"
call ec2 DescribeSubnets --param "SubnetId=$PRIV"

step 'ec2 DescribeRouteTables Filter vpc-id'
call ec2 DescribeRouteTables --param Filter.1.Name=vpc-id --param "Filter.1.Value.1=$VPC"

step 'ec2 CreateSecurityGroup'
call ec2 CreateSecurityGroup --param GroupName=aegis-matrix --param GroupDescription=matrix \
  --param "VpcId=$VPC" --param TagSpecification.1.ResourceType=security-group \
  --param TagSpecification.1.Tag.1.Key=project --param TagSpecification.1.Tag.1.Value=aegis
SG=$(idof groupId)
printf '  -> groupId=%s\n' "$SG"

step 'ec2 AuthorizeSecurityGroupIngress 5432 from 10.20.0.0/16'
call ec2 AuthorizeSecurityGroupIngress --param "GroupId=$SG" \
  --param IpPermissions.1.IpProtocol=tcp --param IpPermissions.1.FromPort=5432 --param IpPermissions.1.ToPort=5432 \
  --param IpPermissions.1.IpRanges.1.CidrIp=10.20.0.0/16

step 'ec2 DescribeSecurityGroups'
call ec2 DescribeSecurityGroups

step 'ec2 CreateSubnet with an unknown VPC (validation before creation)'
call ec2 CreateSubnet --param VpcId=vpc-00000000000deadbe --param CidrBlock=10.99.0.0/24

step 's3 CreateBucket'
call s3 CreateBucket --param bucket=aegis-matrix-bucket --param method=PUT

step 's3 PutObject'
call s3 PutObject --param bucket=aegis-matrix-bucket --param key=probe/hello.txt --param method=PUT --param _body=aegis-layer2-probe

step 's3 GetObject'
call s3 GetObject --param bucket=aegis-matrix-bucket --param key=probe/hello.txt

step 's3 ListObjectsV2'
call s3 ListObjectsV2 --param bucket=aegis-matrix-bucket --param _query=list-type=2

step 's3 DeleteObject'
call s3 DeleteObject --param bucket=aegis-matrix-bucket --param key=probe/hello.txt --param method=DELETE

step 's3 DeleteBucket'
call s3 DeleteBucket --param bucket=aegis-matrix-bucket --param method=DELETE

step 's3 ListBuckets (empty after delete)'
call s3 ListBuckets

step 'iam CreateRole'
call iam CreateRole --param RoleName=aegis-matrix-role \
  --param 'AssumeRolePolicyDocument={"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}'

step 'iam AttachRolePolicy'
call iam AttachRolePolicy --param RoleName=aegis-matrix-role --param PolicyArn=arn:aws:iam::aws:policy/ReadOnlyAccess

step 'iam GetRole'
call iam GetRole --param RoleName=aegis-matrix-role

step 'iam ListAttachedRolePolicies'
call iam ListAttachedRolePolicies --param RoleName=aegis-matrix-role

step 'eks CreateCluster (valid shape)'
call eks CreateCluster --param name=aegis-matrix-eks --param version=1.33 \
  --param roleArn=arn:aws:iam::000000000000:role/aegis-matrix-role \
  --param "resourcesVpcConfig={\"subnetIds\":[\"$PUB\"]}"

step 'eks CreateCluster (missing roleArn, to show validation order)'
call eks CreateCluster --param name=aegis-matrix-eks2

step 'rds CreateDBInstance'
call rds CreateDBInstance --param DBInstanceIdentifier=aegis-matrix-rds --param DBInstanceClass=db.t4g.micro \
  --param Engine=postgres --param AllocatedStorage=20 --param MasterUsername=aegis \
  --param MasterUserPassword=probe-not-a-secret

printf '\n### matrix complete\n'
