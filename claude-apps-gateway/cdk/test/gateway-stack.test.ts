import * as cdk from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import { GatewayStack, GatewayStackProps } from '../lib/claude-gateway-stack';

const ACCOUNT = '111122223333';
const REGION = 'ap-southeast-2';

const PASS2: GatewayStackProps = {
  env: { account: ACCOUNT, region: REGION },
  imageReady: true,
  imageTag: '2.1.218-config123',
  adminImageTag: 'admin123',
  publicUrl: 'https://claude-gateway.internal.example.com',
  adminPublicUrl: 'https://claude-gateway-admin.internal.example.com',
  certArn: `arn:aws:acm:${REGION}:${ACCOUNT}:certificate/abc-123`,
  zoneName: 'internal.example.com',
  zoneId: 'Z123456ABCDEFG',
  vpcId: 'vpc-0123456789abcdef0',
  vpcCidr: '10.72.0.0/20',
  availabilityZones: ['ap-southeast-2a', 'ap-southeast-2b'],
  appSubnetIds: ['subnet-0123456789abcde01', 'subnet-0123456789abcde02'],
  dbSubnetIds: ['subnet-0123456789abcde03', 'subnet-0123456789abcde04'],
  appSubnetRouteTableIds: ['rtb-0123456789abcde01', 'rtb-0123456789abcde02'],
  ingressSecurityGroupId: 'sg-0123456789abcdef0',
};

function synth(props: GatewayStackProps): Template {
  const app = new cdk.App({ context: { retainData: 'false' } });
  return Template.fromStack(new GatewayStack(app, 'TestStack', props));
}

describe('image bootstrap pass', () => {
  const template = synth({
    env: PASS2.env,
    imageReady: false,
    imageTag: PASS2.imageTag,
    adminImageTag: PASS2.adminImageTag,
  });

  test('creates separate gateway and admin image repositories only', () => {
    template.resourceCountIs('AWS::ECR::Repository', 2);
    template.hasResourceProperties('AWS::ECR::Repository', {
      ImageTagMutability: 'IMMUTABLE',
      ImageScanningConfiguration: { ScanOnPush: true },
    });
    template.resourceCountIs('AWS::ECS::Service', 0);
    template.resourceCountIs('AWS::RDS::DBInstance', 0);
  });
});

describe('full existing-VPC deployment', () => {
  const template = synth(PASS2);

  test('deploys gateway and private admin console behind one internal IPv4 ALB', () => {
    template.resourceCountIs('AWS::ECS::Service', 2);
    template.resourceCountIs('AWS::ElasticLoadBalancingV2::LoadBalancer', 1);
    template.hasResourceProperties('AWS::ElasticLoadBalancingV2::LoadBalancer', {
      Scheme: 'internal',
      IpAddressType: 'ipv4',
      LoadBalancerAttributes: Match.arrayWith([
        { Key: 'idle_timeout.timeout_seconds', Value: '3600' },
      ]),
    });
    template.hasResourceProperties('AWS::ElasticLoadBalancingV2::ListenerRule', {
      Conditions: Match.arrayWith([
        Match.objectLike({
          Field: 'host-header',
          HostHeaderConfig: { Values: ['claude-gateway-admin.internal.example.com'] },
        }),
      ]),
    });
  });

  test('places RDS only in the supplied isolated database subnets', () => {
    template.hasResourceProperties('AWS::RDS::DBSubnetGroup', {
      SubnetIds: ['subnet-0123456789abcde03', 'subnet-0123456789abcde04'],
    });
    template.hasResourceProperties('AWS::RDS::DBInstance', { PubliclyAccessible: false });
  });

  test('uses the supplied app subnets and creates private service endpoints', () => {
    template.resourceCountIs('AWS::EC2::VPCEndpoint', 8);
    template.hasResourceProperties('AWS::EC2::VPCEndpoint', {
      VpcEndpointType: 'Interface',
      SubnetIds: ['subnet-0123456789abcde01', 'subnet-0123456789abcde02'],
    });
    template.hasResourceProperties('AWS::EC2::VPCEndpoint', {
      VpcEndpointType: 'Gateway',
      RouteTableIds: ['rtb-0123456789abcde01', 'rtb-0123456789abcde02'],
    });
  });

  test('allows ALB ingress from the dedicated Client VPN security group', () => {
    template.hasResourceProperties('AWS::EC2::SecurityGroupIngress', {
      IpProtocol: 'tcp',
      FromPort: 443,
      ToPort: 443,
      SourceSecurityGroupId: 'sg-0123456789abcdef0',
    });
    template.hasResourceProperties('AWS::EC2::SecurityGroupIngress', {
      IpProtocol: 'tcp',
      FromPort: 443,
      ToPort: 443,
      SourceSecurityGroupId: Match.anyValue(),
      Description: 'admin console backend to gateway listener',
    });
  });

  test('restricts Bedrock invocation to AU profiles', () => {
    const rendered = JSON.stringify(template.toJSON());
    expect(rendered).toContain('inference-profile/au.anthropic.*');
    expect(rendered).toContain('foundation-model/anthropic.*');
    expect(rendered).toContain('bedrock:InferenceProfileArn');
    expect(rendered).not.toContain('inference-profile/global.anthropic.*');
  });

  test('passes a curated mutable model list to the gateway', () => {
    template.hasResourceProperties('AWS::ECS::TaskDefinition', {
      ContainerDefinitions: Match.arrayWith([
        Match.objectLike({
          Name: 'gateway',
          Environment: Match.arrayWith([
            { Name: 'GATEWAY_ADMIN_ROLE', Value: 'ClaudeGateway.Admin' },
            Match.objectLike({ Name: 'ALLOWED_MODELS_RAW' }),
            Match.objectLike({ Name: 'AVAILABLE_MODELS_RAW' }),
          ]),
        }),
      ]),
    });
    template.hasOutput('GatewayTaskDefinitionArn', {
      Value: Match.anyValue(),
    });
  });

  test('admin console can update only the gateway service and task definition', () => {
    const policies = template.findResources('AWS::IAM::Policy');
    const rendered = JSON.stringify(policies);
    expect(rendered).toContain('ecs:DescribeServices');
    expect(rendered).toContain('ecs:UpdateService');
    expect(rendered).toContain('ecs:DescribeTaskDefinition');
    expect(rendered).toContain('ecs:RegisterTaskDefinition');
    expect(rendered).toContain('task-definition/claude-gateway-gateway:*');
  });

  test('uses generated secrets rather than template literals', () => {
    template.hasResourceProperties('AWS::SecretsManager::Secret', {
      Name: 'claude-gateway-oidc-client-secret',
      GenerateSecretString: Match.objectLike({ PasswordLength: 40 }),
      SecretString: Match.absent(),
    });
    template.hasResourceProperties('AWS::SecretsManager::Secret', {
      Name: 'claude-gateway-admin-session-secret',
      GenerateSecretString: Match.objectLike({ PasswordLength: 44 }),
    });
  });
});

describe('deployment contract validation', () => {
  test('requires an existing VPC and explicit subnet inventory', () => {
    expect(() => synth({ ...PASS2, vpcId: undefined })).toThrow(/vpcId/);
    expect(() => synth({ ...PASS2, appSubnetIds: undefined })).toThrow(/appSubnetIds/);
    expect(() => synth({ ...PASS2, dbSubnetIds: ['subnet-0123456789abcde03'] })).toThrow(/dbSubnetIds/);
  });

  test('requires a private ingress boundary', () => {
    expect(() => synth({
      ...PASS2,
      ingressSecurityGroupId: undefined,
      ingressCidr: undefined,
    })).toThrow(/ingressSecurityGroupId/);
  });

  test('rejects non-AU model profiles', () => {
    expect(() => synth({
      ...PASS2,
      models: [{ gatewayId: 'test', label: 'Test', profileId: 'global.anthropic.test' }],
      enabledModelIds: ['test'],
    })).toThrow(/au\.anthropic/);
  });
});
