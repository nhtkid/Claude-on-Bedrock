import * as cdk from 'aws-cdk-lib';
import { Construct } from 'constructs';
import * as acm from 'aws-cdk-lib/aws-certificatemanager';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as logs from 'aws-cdk-lib/aws-logs';
import * as route53 from 'aws-cdk-lib/aws-route53';
import { DeploymentConfig } from './deployment-config';
import { NetworkStack } from './network-stack';

export interface AccessStackProps extends cdk.StackProps {
  readonly config: DeploymentConfig;
  readonly network: NetworkStack;
}

export class AccessStack extends cdk.Stack {
  public readonly privateZone: route53.IHostedZone;
  public readonly certificate: acm.ICertificate;
  public readonly ingressSecurityGroup?: ec2.ISecurityGroup;
  public readonly ingressCidr?: string;
  public readonly clientVpnEndpointId?: string;
  public readonly gatewayEndpointClientSecurityGroup?: ec2.ISecurityGroup;
  public readonly adminEndpointClientSecurityGroup?: ec2.ISecurityGroup;

  constructor(scope: Construct, id: string, props: AccessStackProps) {
    super(scope, id, props);
    const { config, network } = props;
    const vpc = network.vpc;
    if (config.endpointMode === 'create') {
      this.gatewayEndpointClientSecurityGroup = new ec2.SecurityGroup(this, 'GatewayEndpointClientSecurityGroup', {
        vpc,
        description: 'Attached to gateway tasks for least-privilege VPC endpoint access',
        allowAllOutbound: true,
      });
      this.adminEndpointClientSecurityGroup = new ec2.SecurityGroup(this, 'AdminEndpointClientSecurityGroup', {
        vpc,
        description: 'Attached to admin tasks for least-privilege VPC endpoint access',
        allowAllOutbound: true,
      });
      tagCreated(this.gatewayEndpointClientSecurityGroup, config.deploymentId);
      tagCreated(this.adminEndpointClientSecurityGroup, config.deploymentId);
    } else if (config.endpointClientSecurityGroupId) {
      const importedClientSg = ec2.SecurityGroup.fromSecurityGroupId(
        this,
        'ImportedEndpointClientSecurityGroup',
        config.endpointClientSecurityGroupId,
        { mutable: false },
      );
      this.gatewayEndpointClientSecurityGroup = importedClientSg;
      this.adminEndpointClientSecurityGroup = importedClientSg;
    }

    this.privateZone = config.dnsMode === 'create'
      ? new route53.PrivateHostedZone(this, 'PrivateZone', {
          zoneName: config.privateZoneName,
          vpc,
          comment: `Private Claude Gateway names for ${config.deploymentId}`,
        })
      : route53.HostedZone.fromHostedZoneAttributes(this, 'ImportedPrivateZone', {
          hostedZoneId: config.privateZoneId!,
          zoneName: config.privateZoneName,
        });
    if (config.dnsMode === 'create') tagCreated(this.privateZone, config.deploymentId);

    if (config.certificateMode === 'request-public') {
      const publicZone = route53.PublicHostedZone.fromPublicHostedZoneAttributes(
        this,
        'PublicValidationZone',
        { hostedZoneId: config.publicZoneId!, zoneName: config.publicZoneName! },
      );
      this.certificate = new acm.Certificate(this, 'GatewayCertificate', {
        domainName: config.gatewayHostname,
        subjectAlternativeNames: [config.adminHostname],
        validation: acm.CertificateValidation.fromDns(publicZone),
      });
      tagCreated(this.certificate, config.deploymentId);
    } else {
      this.certificate = acm.Certificate.fromCertificateArn(
        this,
        'ImportedGatewayCertificate',
        config.certificateArn!,
      );
    }

    if (config.endpointMode === 'create') {
      const endpointSubnets = config.endpointPlacement === 'per-az'
        ? network.appSubnets
        : network.appSubnets.slice(0, 1);
      const endpointSg = new ec2.SecurityGroup(this, 'EndpointSecurityGroup', {
        vpc,
        description: 'HTTPS from Claude Gateway application subnets to AWS service endpoints',
        allowAllOutbound: true,
      });
      endpointSg.connections.allowFrom(
        this.gatewayEndpointClientSecurityGroup!,
        ec2.Port.tcp(443),
        'gateway tasks to endpoints',
      );
      endpointSg.connections.allowFrom(
        this.adminEndpointClientSecurityGroup!,
        ec2.Port.tcp(443),
        'admin tasks to endpoints',
      );
      tagCreated(endpointSg, config.deploymentId);
      const add = (endpointId: string, service: ec2.InterfaceVpcEndpointAwsService) => {
        const endpoint = new ec2.InterfaceVpcEndpoint(this, endpointId, {
          vpc,
          service,
          subnets: { subnets: endpointSubnets },
          securityGroups: [endpointSg],
          privateDnsEnabled: true,
        });
        tagCreated(endpoint, config.deploymentId);
      };
      add('BedrockRuntimeEndpoint', ec2.InterfaceVpcEndpointAwsService.BEDROCK_RUNTIME);
      add('SecretsManagerEndpoint', ec2.InterfaceVpcEndpointAwsService.SECRETS_MANAGER);
      add('EcrApiEndpoint', ec2.InterfaceVpcEndpointAwsService.ECR);
      add('EcrDockerEndpoint', ec2.InterfaceVpcEndpointAwsService.ECR_DOCKER);
      add('CloudWatchLogsEndpoint', ec2.InterfaceVpcEndpointAwsService.CLOUDWATCH_LOGS);
      add('CloudWatchMonitoringEndpoint', ec2.InterfaceVpcEndpointAwsService.CLOUDWATCH_MONITORING);
      add('EcsEndpoint', ec2.InterfaceVpcEndpointAwsService.ECS);
      const s3 = new ec2.GatewayVpcEndpoint(this, 'S3Endpoint', {
        vpc,
        service: ec2.GatewayVpcEndpointAwsService.S3,
        subnets: [{ subnets: network.appSubnets }],
      });
      tagCreated(s3, config.deploymentId);
    }

    if (config.vpnMode === 'create') {
      const vpnSg = new ec2.SecurityGroup(this, 'ClientVpnSecurityGroup', {
        vpc,
        description: 'AWS Client VPN target-network security group',
        allowAllOutbound: true,
      });
      const vpnLogGroup = new logs.LogGroup(this, 'ClientVpnLogGroup', {
        logGroupName: `/${config.gatewayName}/client-vpn`,
        retention: logs.RetentionDays.ONE_MONTH,
        removalPolicy: cdk.RemovalPolicy.DESTROY,
      });
      const associationSubnets = config.vpnAssociationMode === 'per-az'
        ? network.appSubnets
        : network.appSubnets.slice(0, 1);
      const endpoint = new ec2.ClientVpnEndpoint(this, 'ClientVpnEndpoint', {
        vpc,
        cidr: config.vpnClientCidr,
        serverCertificateArn: config.vpnServerCertificateArn!,
        clientCertificateArn: config.vpnClientCertificateArn!,
        dnsServers: [vpcResolverAddress(config.vpcCidr)],
        securityGroups: [vpnSg],
        vpcSubnets: { subnets: associationSubnets },
        splitTunnel: true,
        logging: true,
        logGroup: vpnLogGroup,
        authorizeAllUsersToVpcCidr: true,
        selfServicePortal: false,
        clientLoginBanner: 'Private experimental Claude Apps Gateway access',
      });
      this.ingressSecurityGroup = vpnSg;
      this.clientVpnEndpointId = endpoint.endpointId;
      tagCreated(vpnSg, config.deploymentId);
      tagCreated(vpnLogGroup, config.deploymentId);
      tagCreated(endpoint, config.deploymentId);
    } else {
      if (config.ingressSecurityGroupId) {
        this.ingressSecurityGroup = ec2.SecurityGroup.fromSecurityGroupId(
          this,
          'ImportedIngressSecurityGroup',
          config.ingressSecurityGroupId,
          { mutable: false },
        );
      }
      this.ingressCidr = config.ingressCidr;
      this.clientVpnEndpointId = config.importedVpnEndpointId;
    }

    new cdk.CfnOutput(this, 'PrivateHostedZoneId', { value: this.privateZone.hostedZoneId });
    new cdk.CfnOutput(this, 'GatewayCertificateArn', { value: this.certificate.certificateArn });
    if (this.clientVpnEndpointId) {
      new cdk.CfnOutput(this, 'ClientVpnEndpointId', { value: this.clientVpnEndpointId });
    }
    if (this.ingressSecurityGroup) {
      new cdk.CfnOutput(this, 'ClientVpnSecurityGroupId', {
        value: this.ingressSecurityGroup.securityGroupId,
      });
    }
  }
}

function tagCreated(resource: Construct, deploymentId: string): void {
  cdk.Tags.of(resource).add('ClaudeGatewayDeploymentId', deploymentId);
  cdk.Tags.of(resource).add('ClaudeGatewayOrigin', 'created_by_deployment');
}

function vpcResolverAddress(cidr: string): string {
  const [address] = cidr.split('/');
  const octets = address.split('.').map((part) => Number.parseInt(part, 10));
  if (octets.length !== 4 || octets.some((octet) => !Number.isInteger(octet) || octet < 0 || octet > 255)) {
    throw new Error(`vpcCidr must be an IPv4 CIDR so Client VPN DNS can use the VPC resolver: ${cidr}`);
  }
  let value = ((octets[0] << 24) >>> 0) + (octets[1] << 16) + (octets[2] << 8) + octets[3] + 2;
  value >>>= 0;
  return [24, 16, 8, 0].map((shift) => (value >>> shift) & 255).join('.');
}
