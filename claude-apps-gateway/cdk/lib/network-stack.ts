import * as cdk from 'aws-cdk-lib';
import { Construct } from 'constructs';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import { DeploymentConfig } from './deployment-config';

export interface NetworkStackProps extends cdk.StackProps {
  readonly config: DeploymentConfig;
}

export class NetworkStack extends cdk.Stack {
  public readonly vpc: ec2.IVpc;
  public readonly publicSubnets: ec2.ISubnet[];
  public readonly appSubnets: ec2.ISubnet[];
  public readonly dbSubnets: ec2.ISubnet[];

  constructor(scope: Construct, id: string, props: NetworkStackProps) {
    super(scope, id, props);
    const { config } = props;

    if (config.vpcMode === 'create') {
      const vpc = new ec2.Vpc(this, 'Vpc', {
        vpcName: `${config.gatewayName}-vpc`,
        ipAddresses: ec2.IpAddresses.cidr(config.vpcCidr),
        maxAzs: config.azCount,
        natGateways: config.natMode === 'per-az' ? config.azCount : 1,
        restrictDefaultSecurityGroup: true,
        subnetConfiguration: [
          { name: 'public', subnetType: ec2.SubnetType.PUBLIC, cidrMask: 24 },
          { name: 'application', subnetType: ec2.SubnetType.PRIVATE_WITH_EGRESS, cidrMask: 24 },
          { name: 'database', subnetType: ec2.SubnetType.PRIVATE_ISOLATED, cidrMask: 24 },
        ],
      });
      this.vpc = vpc;
      this.publicSubnets = vpc.selectSubnets({ subnetGroupName: 'public' }).subnets;
      this.appSubnets = vpc.selectSubnets({ subnetGroupName: 'application' }).subnets;
      this.dbSubnets = vpc.selectSubnets({ subnetGroupName: 'database' }).subnets;
      tagCreated(vpc, config.deploymentId);
    } else {
      const imported = config.importedNetwork!;
      if (config.subnetMode === 'import') {
        this.vpc = ec2.Vpc.fromVpcAttributes(this, 'ImportedVpc', {
          vpcId: imported.vpcId,
          vpcCidrBlock: imported.vpcCidr,
          availabilityZones: imported.availabilityZones,
          publicSubnetIds: imported.publicSubnetIds,
          publicSubnetRouteTableIds: imported.publicSubnetRouteTableIds,
          privateSubnetIds: imported.appSubnetIds,
          privateSubnetRouteTableIds: imported.appSubnetRouteTableIds,
          isolatedSubnetIds: imported.dbSubnetIds,
          isolatedSubnetRouteTableIds: imported.dbSubnetRouteTableIds,
        });
        this.publicSubnets = this.vpc.publicSubnets;
        this.appSubnets = this.vpc.privateSubnets;
        this.dbSubnets = this.vpc.isolatedSubnets;
      } else {
        this.vpc = ec2.Vpc.fromVpcAttributes(this, 'ImportedVpc', {
          vpcId: imported.vpcId,
          vpcCidrBlock: imported.vpcCidr,
          availabilityZones: imported.availabilityZones,
        });
        const created = createSubnetFamily(this, config, this.vpc, imported.availabilityZones);
        this.publicSubnets = created.publicSubnets;
        this.appSubnets = created.appSubnets;
        this.dbSubnets = created.dbSubnets;
      }

      if (config.egressMode === 'create') {
        createNatEgress(this, config, this.vpc, this.publicSubnets, this.appSubnets);
      } else if (config.subnetMode === 'create') {
        addImportedEgressRoutes(this, config, this.appSubnets);
      }
    }

    new cdk.CfnOutput(this, 'VpcId', { value: this.vpc.vpcId });
    new cdk.CfnOutput(this, 'VpcCidr', { value: this.vpc.vpcCidrBlock });
    new cdk.CfnOutput(this, 'AvailabilityZones', {
      value: this.appSubnets.map((subnet) => subnet.availabilityZone).join(','),
    });
    outputIds(this, 'PublicSubnetIds', this.publicSubnets.map((subnet) => subnet.subnetId));
    outputIds(this, 'AppSubnetIds', this.appSubnets.map((subnet) => subnet.subnetId));
    outputIds(this, 'DbSubnetIds', this.dbSubnets.map((subnet) => subnet.subnetId));
    outputIds(this, 'PublicSubnetRouteTableIds', this.publicSubnets.map((subnet) => subnet.routeTable.routeTableId));
    outputIds(this, 'AppSubnetRouteTableIds', this.appSubnets.map((subnet) => subnet.routeTable.routeTableId));
    outputIds(this, 'DbSubnetRouteTableIds', this.dbSubnets.map((subnet) => subnet.routeTable.routeTableId));
  }
}

function createSubnetFamily(
  stack: cdk.Stack,
  config: DeploymentConfig,
  vpc: ec2.IVpc,
  availabilityZones: string[],
): { publicSubnets: ec2.ISubnet[]; appSubnets: ec2.ISubnet[]; dbSubnets: ec2.ISubnet[] } {
  const prefix = Number.parseInt(config.vpcCidr.split('/')[1] ?? '', 10);
  const subnetCount = config.azCount * 3;
  if (!Number.isInteger(prefix) || prefix > 24 || 2 ** (24 - prefix) < subnetCount) {
    throw new Error(`${config.vpcCidr} cannot provide ${subnetCount} complete /24 subnet-family members.`);
  }
  const cidrs = config.createdSubnetCidrs;
  const tiers = ['public', 'application', 'database'] as const;
  const result: Record<typeof tiers[number], ec2.ISubnet[]> = {
    public: [], application: [], database: [],
  };

  let internetGatewayId = config.internetGatewayId;
  let internetGatewayAttachment: ec2.CfnVPCGatewayAttachment | undefined;
  if (!internetGatewayId && config.egressMode === 'create') {
    const internetGateway = new ec2.CfnInternetGateway(stack, 'InternetGateway');
    internetGatewayAttachment = new ec2.CfnVPCGatewayAttachment(stack, 'InternetGatewayAttachment', {
      vpcId: vpc.vpcId,
      internetGatewayId: internetGateway.ref,
    });
    tagCreated(internetGateway, config.deploymentId);
    tagCreated(internetGatewayAttachment, config.deploymentId);
    internetGatewayId = internetGateway.ref;
  }

  tiers.forEach((tier, tierIndex) => {
    availabilityZones.forEach((availabilityZone, azIndex) => {
      const suffix = `${title(tier)}${azIndex + 1}`;
      const subnet = new ec2.CfnSubnet(stack, `${suffix}Subnet`, {
        vpcId: vpc.vpcId,
        availabilityZone,
        cidrBlock: cidrs[(tierIndex * config.azCount) + azIndex],
        mapPublicIpOnLaunch: tier === 'public',
        tags: [
          { key: 'Name', value: `${config.gatewayName}-${tier}-${availabilityZone}` },
          { key: 'Tier', value: tier },
        ],
      });
      const routeTable = new ec2.CfnRouteTable(stack, `${suffix}RouteTable`, { vpcId: vpc.vpcId });
      const association = new ec2.CfnSubnetRouteTableAssociation(stack, `${suffix}RouteTableAssociation`, {
        subnetId: subnet.ref,
        routeTableId: routeTable.ref,
      });
      tagCreated(subnet, config.deploymentId);
      tagCreated(routeTable, config.deploymentId);
      tagCreated(association, config.deploymentId);
      const importedSubnet = ec2.Subnet.fromSubnetAttributes(stack, `${suffix}Reference`, {
        subnetId: subnet.ref,
        availabilityZone,
        routeTableId: routeTable.ref,
      });
      result[tier].push(importedSubnet);

      if (tier === 'public' && internetGatewayId) {
        const publicRoute = new ec2.CfnRoute(stack, `${suffix}InternetRoute`, {
          routeTableId: routeTable.ref,
          destinationCidrBlock: '0.0.0.0/0',
          gatewayId: internetGatewayId,
        });
        if (internetGatewayAttachment) publicRoute.addDependency(internetGatewayAttachment);
        tagCreated(publicRoute, config.deploymentId);
      }
    });
  });
  return { publicSubnets: result.public, appSubnets: result.application, dbSubnets: result.database };
}

function createNatEgress(
  stack: cdk.Stack,
  config: DeploymentConfig,
  vpc: ec2.IVpc,
  publicSubnets: ec2.ISubnet[],
  appSubnets: ec2.ISubnet[],
): void {
  const natCount = config.natMode === 'per-az' ? config.azCount : 1;
  const natGateways = Array.from({ length: natCount }, (_, index) => {
    const eip = new ec2.CfnEIP(stack, `NatEip${index + 1}`, { domain: 'vpc' });
    const nat = new ec2.CfnNatGateway(stack, `NatGateway${index + 1}`, {
      allocationId: eip.attrAllocationId,
      subnetId: publicSubnets[index].subnetId,
    });
    tagCreated(eip, config.deploymentId);
    tagCreated(nat, config.deploymentId);
    return nat;
  });
  appSubnets.forEach((subnet, index) => {
    const nat = natGateways[config.natMode === 'per-az' ? index : 0];
    const route = new ec2.CfnRoute(stack, `ApplicationNatRoute${index + 1}`, {
      routeTableId: subnet.routeTable.routeTableId,
      destinationCidrBlock: '0.0.0.0/0',
      natGatewayId: nat.ref,
    });
    route.addDependency(nat);
    tagCreated(route, config.deploymentId);
  });
  void vpc;
}

function addImportedEgressRoutes(
  stack: cdk.Stack,
  config: DeploymentConfig,
  appSubnets: ec2.ISubnet[],
): void {
  appSubnets.forEach((subnet, index) => {
    const target = config.importedEgressTargets.length === 1
      ? config.importedEgressTargets[0]
      : config.importedEgressTargets[index];
    const base: ec2.CfnRouteProps = {
      routeTableId: subnet.routeTable.routeTableId,
      destinationCidrBlock: '0.0.0.0/0',
    };
    let props: ec2.CfnRouteProps;
    if (target.startsWith('nat-')) props = { ...base, natGatewayId: target };
    else if (target.startsWith('tgw-')) props = { ...base, transitGatewayId: target };
    else if (target.startsWith('eni-')) props = { ...base, networkInterfaceId: target };
    else if (target.startsWith('i-')) props = { ...base, instanceId: target };
    else throw new Error(`Unsupported imported managed-egress target: ${target}`);
    const route = new ec2.CfnRoute(stack, `ApplicationImportedEgressRoute${index + 1}`, props);
    tagCreated(route, config.deploymentId);
  });
}

function outputIds(stack: cdk.Stack, id: string, values: string[]): void {
  new cdk.CfnOutput(stack, id, { value: values.join(',') });
}

function title(value: string): string {
  return value[0].toUpperCase() + value.slice(1);
}

function tagCreated(resource: Construct, deploymentId: string): void {
  cdk.Tags.of(resource).add('ClaudeGatewayDeploymentId', deploymentId);
  cdk.Tags.of(resource).add('ClaudeGatewayOrigin', 'created_by_deployment');
}
