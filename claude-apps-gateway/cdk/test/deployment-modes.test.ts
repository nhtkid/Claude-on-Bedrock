import * as cdk from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import { AccessStack } from '../lib/access-stack';
import { GatewayStack } from '../lib/claude-gateway-stack';
import { DeploymentConfig, validateDeploymentConfig } from '../lib/deployment-config';
import { NetworkStack } from '../lib/network-stack';

const ACCOUNT = '111122223333';
const REGION = 'ap-southeast-2';
const ENV = { account: ACCOUNT, region: REGION };

function baseConfig(overrides: Partial<DeploymentConfig> = {}): DeploymentConfig {
  return {
    deploymentId: 'test-deployment',
    mode: 'express',
    region: REGION,
    gatewayName: 'claude-gateway',
    networkMode: 'create',
    vpcMode: 'create',
    subnetMode: 'create',
    egressMode: 'create',
    vpcCidr: '10.72.0.0/20',
    azCount: 2,
    natMode: 'single',
    importedEgressTargets: [],
    createdSubnetCidrs: [],
    vpnMode: 'create',
    vpnAssociationMode: 'single',
    vpnClientCidr: '10.73.0.0/22',
    vpnServerCertificateArn: `arn:aws:acm:${REGION}:${ACCOUNT}:certificate/vpn-server`,
    vpnClientCertificateArn: `arn:aws:acm:${REGION}:${ACCOUNT}:certificate/vpn-client-root`,
    endpointMode: 'create',
    endpointPlacement: 'single',
    importedEndpointIds: [],
    dnsMode: 'create',
    privateZoneName: 'internal.example.com',
    certificateMode: 'request-public',
    publicZoneName: 'example.com',
    publicZoneId: 'ZPUBLIC123',
    gatewayHostname: 'gateway.internal.example.com',
    adminHostname: 'admin.internal.example.com',
    gatewayTaskCount: 1,
    adminTaskCount: 1,
    rdsMultiAz: false,
    retainData: false,
    imageReady: true,
    imageTag: '2.1.218-test',
    adminImageTag: 'admin-test',
    claudeVersion: '2.1.218',
    adminRole: 'ClaudeGateway.Admin',
    ...overrides,
  };
}

function stacks(config: DeploymentConfig): {
  network: NetworkStack;
  access: AccessStack;
  runtime: GatewayStack;
} {
  validateDeploymentConfig(config);
  const app = new cdk.App({ context: { retainData: String(config.retainData) } });
  const network = new NetworkStack(app, 'Network', { env: ENV, config });
  const access = new AccessStack(app, 'Access', { env: ENV, config, network });
  const runtime = new GatewayStack(app, 'Runtime', {
    env: ENV,
    imageReady: true,
    imageTag: config.imageTag,
    adminImageTag: config.adminImageTag,
    gatewayName: config.gatewayName,
    publicUrl: `https://${config.gatewayHostname}`,
    adminPublicUrl: `https://${config.adminHostname}`,
    vpc: network.vpc,
    appSubnets: network.appSubnets,
    dbSubnets: network.dbSubnets,
    taskSubnets: config.mode === 'express' ? network.appSubnets.slice(0, 1) : network.appSubnets,
    certificate: access.certificate,
    privateZone: access.privateZone,
    ingressSecurityGroup: access.ingressSecurityGroup,
    ingressCidr: access.ingressCidr,
    gatewayAdditionalSecurityGroups: access.gatewayEndpointClientSecurityGroup
      ? [access.gatewayEndpointClientSecurityGroup]
      : [],
    adminAdditionalSecurityGroups: access.adminEndpointClientSecurityGroup
      ? [access.adminEndpointClientSecurityGroup]
      : [],
    createVpcEndpoints: false,
    gatewayTaskCount: config.gatewayTaskCount,
    adminTaskCount: config.adminTaskCount,
    rdsMultiAz: config.rdsMultiAz,
    deploymentId: config.deploymentId,
  });
  return { network, access, runtime };
}

describe('Express create-all deployment', () => {
  const deployment = stacks(baseConfig());
  const network = Template.fromStack(deployment.network);
  const access = Template.fromStack(deployment.access);
  const runtime = Template.fromStack(deployment.runtime);

  test('creates the mandatory two-AZ, six-subnet skeleton with one NAT', () => {
    network.resourceCountIs('AWS::EC2::VPC', 1);
    network.resourceCountIs('AWS::EC2::Subnet', 6);
    network.resourceCountIs('AWS::EC2::NatGateway', 1);
    network.hasResourceProperties('AWS::EC2::Subnet', {
      Tags: Match.arrayWith([{ Key: 'aws-cdk:subnet-name', Value: 'application' }]),
    });
    network.hasResourceProperties('AWS::EC2::Subnet', {
      Tags: Match.arrayWith([{ Key: 'aws-cdk:subnet-name', Value: 'database' }]),
    });
  });

  test('places endpoints and mutual-TLS Client VPN association in one AZ', () => {
    access.resourceCountIs('AWS::EC2::VPCEndpoint', 8);
    access.resourceCountIs('AWS::EC2::ClientVpnTargetNetworkAssociation', 1);
    access.hasResourceProperties('AWS::EC2::ClientVpnEndpoint', {
      SplitTunnel: true,
      DnsServers: ['10.72.0.2'],
      ConnectionLogOptions: Match.objectLike({ Enabled: true }),
      AuthenticationOptions: Match.arrayWith([
        Match.objectLike({ Type: 'certificate-authentication' }),
      ]),
    });
    const interfaceEndpoints = Object.values(access.findResources('AWS::EC2::VPCEndpoint'))
      .filter((resource) => resource.Properties.VpcEndpointType === 'Interface');
    expect(interfaceEndpoints).toHaveLength(7);
    expect(interfaceEndpoints[0].Properties.SubnetIds).toHaveLength(1);
    access.hasResourceProperties('AWS::EC2::SecurityGroupIngress', {
      Description: 'gateway tasks to endpoints',
      FromPort: 443,
      ToPort: 443,
      SourceSecurityGroupId: Match.anyValue(),
    });
    access.hasResourceProperties('AWS::EC2::SecurityGroupIngress', {
      Description: 'admin tasks to endpoints',
      FromPort: 443,
      ToPort: 443,
      SourceSecurityGroupId: Match.anyValue(),
    });
  });

  test('runs one task per service and a Single-AZ database while ALB/RDS span two subnets', () => {
    runtime.hasResourceProperties('AWS::ECS::Service', { DesiredCount: 1 });
    runtime.hasResourceProperties('AWS::ElasticLoadBalancingV2::LoadBalancer', { Scheme: 'internal' });
    const loadBalancer = Object.values(
      runtime.findResources('AWS::ElasticLoadBalancingV2::LoadBalancer'),
    )[0];
    expect(loadBalancer.Properties.Subnets).toHaveLength(2);
    const subnetGroup = Object.values(runtime.findResources('AWS::RDS::DBSubnetGroup'))[0];
    expect(subnetGroup.Properties.SubnetIds).toHaveLength(2);
    runtime.hasResourceProperties('AWS::RDS::DBInstance', {
      MultiAZ: false,
      PubliclyAccessible: false,
    });
    expect(JSON.stringify(runtime.toJSON())).toContain('aws-otel-collector:v0.48.0');
  });
});

describe('Advanced deployment families', () => {
  test('scales complete created families across three AZs', () => {
    const config = baseConfig({
      mode: 'advanced',
      azCount: 3,
      natMode: 'per-az',
      vpnAssociationMode: 'per-az',
      endpointPlacement: 'per-az',
      gatewayTaskCount: 3,
      adminTaskCount: 2,
      rdsMultiAz: true,
    });
    const deployment = stacks(config);
    const network = Template.fromStack(deployment.network);
    const access = Template.fromStack(deployment.access);
    const runtime = Template.fromStack(deployment.runtime);
    network.resourceCountIs('AWS::EC2::Subnet', 9);
    network.resourceCountIs('AWS::EC2::NatGateway', 3);
    access.resourceCountIs('AWS::EC2::ClientVpnTargetNetworkAssociation', 3);
    const interfaceEndpoints = Object.values(access.findResources('AWS::EC2::VPCEndpoint'))
      .filter((resource) => resource.Properties.VpcEndpointType === 'Interface');
    expect(interfaceEndpoints).toHaveLength(7);
    expect(interfaceEndpoints[0].Properties.SubnetIds).toHaveLength(3);
    runtime.hasResourceProperties('AWS::RDS::DBInstance', { MultiAZ: true });
    const services = runtime.findResources('AWS::ECS::Service');
    expect(Object.values(services).map((resource) => resource.Properties.DesiredCount).sort()).toEqual([2, 3]);
  });

  test('fully imported families create no network, VPN, endpoint, zone or certificate resources', () => {
    const imported = importedConfig();
    const deployment = stacks(imported);
    const network = Template.fromStack(deployment.network);
    const access = Template.fromStack(deployment.access);
    network.resourceCountIs('AWS::EC2::VPC', 0);
    network.resourceCountIs('AWS::EC2::Subnet', 0);
    access.resourceCountIs('AWS::EC2::ClientVpnEndpoint', 0);
    access.resourceCountIs('AWS::EC2::VPCEndpoint', 0);
    access.resourceCountIs('AWS::Route53::HostedZone', 0);
    access.resourceCountIs('AWS::CertificateManager::Certificate', 0);
    access.resourceCountIs('AWS::EC2::SecurityGroup', 0);
  });

  test('permits mixed whole families without mixing members inside a family', () => {
    const config = importedConfig({ endpointMode: 'create', dnsMode: 'create' });
    const deployment = stacks(config);
    const network = Template.fromStack(deployment.network);
    const access = Template.fromStack(deployment.access);
    network.resourceCountIs('AWS::EC2::Subnet', 0);
    access.resourceCountIs('AWS::EC2::VPCEndpoint', 8);
    access.resourceCountIs('AWS::Route53::HostedZone', 1);
    access.resourceCountIs('AWS::EC2::ClientVpnEndpoint', 0);
  });

  test('can import a VPC while creating all subnet tiers and reusing a complete egress family', () => {
    const config = importedConfig({
      subnetMode: 'create',
      egressMode: 'import',
      internetGatewayId: 'igw-0123456789abcdef0',
      importedEgressTargets: ['nat-0123456789abcdef0'],
      createdSubnetCidrs: [
        '10.72.0.0/24', '10.72.1.0/24', '10.72.2.0/24',
        '10.72.3.0/24', '10.72.4.0/24', '10.72.5.0/24',
      ],
    });
    const network = Template.fromStack(stacks(config).network);
    network.resourceCountIs('AWS::EC2::VPC', 0);
    network.resourceCountIs('AWS::EC2::Subnet', 6);
    network.resourceCountIs('AWS::EC2::NatGateway', 0);
    network.hasResourceProperties('AWS::EC2::Route', {
      DestinationCidrBlock: '0.0.0.0/0',
      NatGatewayId: 'nat-0123456789abcdef0',
    });
  });

  test('rejects partial imported subnet families', () => {
    const config = importedConfig();
    expect(() => validateDeploymentConfig({
      ...config,
      importedNetwork: { ...config.importedNetwork!, appSubnetIds: ['subnet-app-a'] },
    })).toThrow(/complete selected-AZ family/);
  });
});

function importedConfig(overrides: Partial<DeploymentConfig> = {}): DeploymentConfig {
  return baseConfig({
    mode: 'advanced',
    networkMode: 'import',
    vpcMode: 'import',
    subnetMode: 'import',
    egressMode: 'import',
    importedNetwork: {
      vpcId: 'vpc-0123456789abcdef0',
      vpcCidr: '10.72.0.0/20',
      availabilityZones: ['ap-southeast-2a', 'ap-southeast-2b'],
      publicSubnetIds: ['subnet-public-a', 'subnet-public-b'],
      publicSubnetRouteTableIds: ['rtb-public-a', 'rtb-public-b'],
      appSubnetIds: ['subnet-app-a', 'subnet-app-b'],
      appSubnetRouteTableIds: ['rtb-app-a', 'rtb-app-b'],
      dbSubnetIds: ['subnet-db-a', 'subnet-db-b'],
      dbSubnetRouteTableIds: ['rtb-db-a', 'rtb-db-b'],
    },
    vpnMode: 'import',
    importedVpnEndpointId: 'cvpn-endpoint-123',
    ingressSecurityGroupId: 'sg-vpn123',
    endpointMode: 'import',
    importedEndpointIds: [
      'vpce-bedrock', 'vpce-secrets', 'vpce-ecr-api', 'vpce-ecr-dkr',
      'vpce-logs', 'vpce-monitoring', 'vpce-ecs', 'vpce-s3',
    ],
    dnsMode: 'import',
    privateZoneId: 'ZPRIVATE123',
    certificateMode: 'import',
    certificateArn: `arn:aws:acm:${REGION}:${ACCOUNT}:certificate/gateway`,
    gatewayTaskCount: 2,
    ...overrides,
  });
}
