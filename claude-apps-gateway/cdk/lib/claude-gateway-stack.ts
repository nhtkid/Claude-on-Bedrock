import * as cdk from 'aws-cdk-lib';
import { Construct } from 'constructs';
import * as acm from 'aws-cdk-lib/aws-certificatemanager';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as ecr from 'aws-cdk-lib/aws-ecr';
import * as ecs from 'aws-cdk-lib/aws-ecs';
import * as ecsPatterns from 'aws-cdk-lib/aws-ecs-patterns';
import * as elbv2 from 'aws-cdk-lib/aws-elasticloadbalancingv2';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as logs from 'aws-cdk-lib/aws-logs';
import * as rds from 'aws-cdk-lib/aws-rds';
import * as route53 from 'aws-cdk-lib/aws-route53';
import * as route53Targets from 'aws-cdk-lib/aws-route53-targets';
import * as secretsmanager from 'aws-cdk-lib/aws-secretsmanager';

export interface GatewayModel {
  readonly gatewayId: string;
  readonly label: string;
  readonly profileId: string;
}

export interface GatewayStackProps extends cdk.StackProps {
  readonly publicUrl?: string;
  readonly adminPublicUrl?: string;
  readonly imageTag: string;
  readonly adminImageTag: string;
  readonly certArn?: string;
  readonly zoneName?: string;
  readonly zoneId?: string;
  readonly vpcId?: string;
  readonly vpcCidr?: string;
  readonly availabilityZones?: string[];
  readonly appSubnetIds?: string[];
  readonly dbSubnetIds?: string[];
  readonly appSubnetRouteTableIds?: string[];
  readonly ingressSecurityGroupId?: string;
  readonly ingressCidr?: string;
  readonly createVpcEndpoints?: boolean;
  readonly gatewayName?: string;
  readonly bedrockRegion?: string;
  readonly adminRole?: string;
  readonly models?: GatewayModel[];
  readonly enabledModelIds?: string[];
  readonly imageReady: boolean;
  readonly vpc?: ec2.IVpc;
  readonly appSubnets?: ec2.ISubnet[];
  readonly dbSubnets?: ec2.ISubnet[];
  readonly taskSubnets?: ec2.ISubnet[];
  readonly certificate?: acm.ICertificate;
  readonly privateZone?: route53.IHostedZone;
  readonly ingressSecurityGroup?: ec2.ISecurityGroup;
  readonly gatewayAdditionalSecurityGroups?: ec2.ISecurityGroup[];
  readonly adminAdditionalSecurityGroups?: ec2.ISecurityGroup[];
  readonly gatewayTaskCount?: number;
  readonly adminTaskCount?: number;
  readonly rdsMultiAz?: boolean;
  readonly retainData?: boolean;
  readonly deploymentId?: string;
}

const DB_NAME = 'claude_gateway';
const DEFAULT_MODELS: GatewayModel[] = [
  {
    gatewayId: 'claude-opus-4-8',
    label: 'Claude Opus 4.8',
    profileId: 'au.anthropic.claude-opus-4-8',
  },
  {
    gatewayId: 'claude-sonnet-5',
    label: 'Claude Sonnet 5',
    profileId: 'au.anthropic.claude-sonnet-5',
  },
  {
    gatewayId: 'claude-haiku-4-5',
    label: 'Claude Haiku 4.5',
    profileId: 'au.anthropic.claude-haiku-4-5-20251001-v1:0',
  },
];

export class GatewayStack extends cdk.Stack {
  constructor(scope: Construct, id: string, props: GatewayStackProps) {
    super(scope, id, props);

    const gatewayName = props.gatewayName ?? 'claude-gateway';
    const bedrockRegion = props.bedrockRegion ?? this.region;
    const adminRole = props.adminRole ?? 'ClaudeGateway.Admin';
    const models = props.models ?? DEFAULT_MODELS;
    const enabledModelIds = props.enabledModelIds ?? models.map((model) => model.gatewayId);
    validateModels(models, enabledModelIds);
    if (props.deploymentId) {
      cdk.Tags.of(this).add('ClaudeGatewayDeploymentId', props.deploymentId);
      cdk.Tags.of(this).add('ClaudeGatewayOrigin', 'created_by_deployment');
    }

    // Image repositories exist in pass 1 so both immutable images can be built
    // before either ECS service is created.
    const gatewayRepo = new ecr.Repository(this, 'GatewayRepo', {
      repositoryName: gatewayName,
      imageScanOnPush: true,
      imageTagMutability: ecr.TagMutability.IMMUTABLE,
      removalPolicy: cdk.RemovalPolicy.DESTROY,
      emptyOnDelete: true,
    });
    const adminRepo = new ecr.Repository(this, 'AdminRepo', {
      repositoryName: `${gatewayName}-admin`,
      imageScanOnPush: true,
      imageTagMutability: ecr.TagMutability.IMMUTABLE,
      removalPolicy: cdk.RemovalPolicy.DESTROY,
      emptyOnDelete: true,
    });
    new cdk.CfnOutput(this, 'GatewayEcrRepositoryUri', { value: gatewayRepo.repositoryUri });
    new cdk.CfnOutput(this, 'AdminEcrRepositoryUri', { value: adminRepo.repositoryUri });

    if (!props.imageReady) {
      new cdk.CfnOutput(this, 'NextStep', {
        value: 'Build and push both images, then rerun the deployer with imageReady=true.',
      });
      return;
    }

    const publicUrl = req(props.publicUrl, 'publicUrl');
    const adminPublicUrl = req(props.adminPublicUrl, 'adminPublicUrl');
    if (!props.ingressSecurityGroup && !props.ingressSecurityGroupId && !props.ingressCidr) {
      throw new Error('Set ingressSecurityGroupId (preferred for AWS Client VPN) or ingressCidr.');
    }

    const gatewayHost = hostname(publicUrl, 'publicUrl');
    const adminHost = hostname(adminPublicUrl, 'adminPublicUrl');
    const vpc = props.vpc ?? importedVpc(this, props);
    const appSubnets = props.appSubnets
      ?? importedSubnets(this, 'AppSubnet', props.appSubnetIds, props.availabilityZones);
    const dbSubnets = props.dbSubnets
      ?? importedSubnets(this, 'DbSubnet', props.dbSubnetIds, props.availabilityZones);
    const taskSubnets = props.taskSubnets ?? appSubnets;
    const privateZone = props.privateZone ?? route53.HostedZone.fromHostedZoneAttributes(this, 'Zone', {
      hostedZoneId: req(props.zoneId, 'zoneId'),
      zoneName: req(props.zoneName, 'zoneName'),
    });
    const certificate = props.certificate ?? acm.Certificate.fromCertificateArn(
      this,
      'Certificate',
      req(props.certArn, 'certArn'),
    );

    const gatewayTaskSg = new ec2.SecurityGroup(this, 'GatewayTaskSg', {
      vpc,
      description: 'Claude Gateway tasks: port 8080 from the internal ALB only',
      allowAllOutbound: true,
    });
    const adminTaskSg = new ec2.SecurityGroup(this, 'AdminTaskSg', {
      vpc,
      description: 'Claude Gateway admin console: port 8080 from the internal ALB only',
      allowAllOutbound: true,
    });

    if (props.createVpcEndpoints ?? true) {
      const endpointSg = new ec2.SecurityGroup(this, 'EndpointSg', {
        vpc,
        description: 'Private AWS service endpoints used by Claude Gateway',
        allowAllOutbound: true,
      });
      endpointSg.connections.allowFrom(gatewayTaskSg, ec2.Port.tcp(443), 'gateway to endpoints');
      endpointSg.connections.allowFrom(adminTaskSg, ec2.Port.tcp(443), 'admin console to endpoints');
      const addEndpoint = (endpointId: string, service: ec2.InterfaceVpcEndpointAwsService) =>
        new ec2.InterfaceVpcEndpoint(this, endpointId, {
          vpc,
          service,
          subnets: { subnets: appSubnets },
          securityGroups: [endpointSg],
          privateDnsEnabled: true,
        });
      addEndpoint('BedrockRuntimeEndpoint', ec2.InterfaceVpcEndpointAwsService.BEDROCK_RUNTIME);
      addEndpoint('SecretsManagerEndpoint', ec2.InterfaceVpcEndpointAwsService.SECRETS_MANAGER);
      addEndpoint('EcrApiEndpoint', ec2.InterfaceVpcEndpointAwsService.ECR);
      addEndpoint('EcrDockerEndpoint', ec2.InterfaceVpcEndpointAwsService.ECR_DOCKER);
      addEndpoint('CloudWatchLogsEndpoint', ec2.InterfaceVpcEndpointAwsService.CLOUDWATCH_LOGS);
      addEndpoint('CloudWatchMonitoringEndpoint', ec2.InterfaceVpcEndpointAwsService.CLOUDWATCH_MONITORING);
      addEndpoint('EcsEndpoint', ec2.InterfaceVpcEndpointAwsService.ECS);

      if (props.appSubnetRouteTableIds?.length) {
        new ec2.CfnVPCEndpoint(this, 'S3Endpoint', {
          serviceName: `com.amazonaws.${this.region}.s3`,
          vpcId: vpc.vpcId,
          vpcEndpointType: 'Gateway',
          routeTableIds: props.appSubnetRouteTableIds,
        });
      }
    }

    const retainData = props.retainData ?? this.node.tryGetContext('retainData') === 'true';
    const database = new rds.DatabaseInstance(this, 'Database', {
      engine: rds.DatabaseInstanceEngine.postgres({ version: rds.PostgresEngineVersion.VER_16 }),
      vpc,
      vpcSubnets: { subnets: dbSubnets },
      instanceType: ec2.InstanceType.of(
        ec2.InstanceClass.BURSTABLE4_GRAVITON,
        ec2.InstanceSize.MICRO,
      ),
      databaseName: DB_NAME,
      credentials: rds.Credentials.fromGeneratedSecret('gateway'),
      allocatedStorage: 20,
      storageType: rds.StorageType.GP3,
      storageEncrypted: true,
      publiclyAccessible: false,
      backupRetention: cdk.Duration.days(retainData ? 7 : 1),
      deletionProtection: retainData,
      removalPolicy: retainData ? cdk.RemovalPolicy.SNAPSHOT : cdk.RemovalPolicy.DESTROY,
      multiAz: props.rdsMultiAz ?? false,
      availabilityZone: props.rdsMultiAz ? undefined : taskSubnets[0].availabilityZone,
    });
    database.connections.allowFrom(gatewayTaskSg, ec2.Port.tcp(5432), 'gateway to PostgreSQL');

    const jwtSecret = generatedSecret(this, 'JwtSecret', `${gatewayName}-jwt-secret`, 44);
    const oidcSecret = generatedSecret(this, 'OidcClientSecret', `${gatewayName}-oidc-client-secret`, 40);
    const adminSessionSecret = generatedSecret(
      this,
      'AdminSessionSecret',
      `${gatewayName}-admin-session-secret`,
      44,
    );

    const gatewayLogGroup = new logs.LogGroup(this, 'GatewayLogGroup', {
      logGroupName: `/${gatewayName}/gateway`,
      retention: logs.RetentionDays.THREE_MONTHS,
      removalPolicy: cdk.RemovalPolicy.DESTROY,
    });
    const adminLogGroup = new logs.LogGroup(this, 'AdminLogGroup', {
      logGroupName: `/${gatewayName}/admin`,
      retention: logs.RetentionDays.THREE_MONTHS,
      removalPolicy: cdk.RemovalPolicy.DESTROY,
    });

    const cluster = new ecs.Cluster(this, 'Cluster', { vpc, clusterName: gatewayName });
    const gatewayTaskRole = new iam.Role(this, 'GatewayTaskRole', {
      assumedBy: new iam.ServicePrincipal('ecs-tasks.amazonaws.com'),
      description: 'Invokes approved Australian Bedrock inference profiles',
    });
    const profileArn = `arn:${this.partition}:bedrock:${bedrockRegion}:${this.account}:inference-profile/au.anthropic.*`;
    gatewayTaskRole.addToPolicy(new iam.PolicyStatement({
      actions: ['bedrock:InvokeModel', 'bedrock:InvokeModelWithResponseStream'],
      resources: [profileArn],
    }));
    gatewayTaskRole.addToPolicy(new iam.PolicyStatement({
      actions: ['bedrock:InvokeModel', 'bedrock:InvokeModelWithResponseStream'],
      resources: [`arn:${this.partition}:bedrock:*::foundation-model/anthropic.*`],
      conditions: { ArnLike: { 'bedrock:InferenceProfileArn': profileArn } },
    }));
    gatewayTaskRole.addToPolicy(new iam.PolicyStatement({
      actions: ['cloudwatch:PutMetricData'],
      resources: ['*'],
    }));

    const gatewayExecutionRole = executionRole(this, 'GatewayExecutionRole');
    gatewayRepo.grantPull(gatewayExecutionRole);
    jwtSecret.grantRead(gatewayExecutionRole);
    oidcSecret.grantRead(gatewayExecutionRole);
    database.secret!.grantRead(gatewayExecutionRole);

    const gatewayFamily = `${gatewayName}-gateway`;
    const gatewayTaskDefinition = new ecs.FargateTaskDefinition(this, 'GatewayTaskDefinition', {
      family: gatewayFamily,
      cpu: 512,
      memoryLimitMiB: 1024,
      taskRole: gatewayTaskRole,
      executionRole: gatewayExecutionRole,
      runtimePlatform: {
        cpuArchitecture: ecs.CpuArchitecture.X86_64,
        operatingSystemFamily: ecs.OperatingSystemFamily.LINUX,
      },
    });
    const modelCatalogJson = JSON.stringify(
      models.map((model) => ({
        gateway_id: model.gatewayId,
        label: model.label,
        profile_id: model.profileId,
      })),
    );
    const allowedModelsRaw = flowList(models.map((model) => model.gatewayId));
    const gatewayContainer = gatewayTaskDefinition.addContainer('gateway', {
      image: ecs.ContainerImage.fromEcrRepository(gatewayRepo, props.imageTag),
      environment: {
        CLAUDE_GATEWAY_LOG_LEVEL: 'info',
        CLAUDE_CONFIG_DIR: '/tmp/.claude',
        CLAUDE_GATEWAY_ALLOW_LOOPBACK: '1',
        DB_HOST: database.dbInstanceEndpointAddress,
        GATEWAY_ADMIN_ROLE: adminRole,
        ALLOWED_MODELS_RAW: allowedModelsRaw,
        AVAILABLE_MODELS_RAW: flowList(enabledModelIds),
      },
      secrets: {
        GATEWAY_JWT_SECRET: ecs.Secret.fromSecretsManager(jwtSecret),
        OIDC_CLIENT_SECRET: ecs.Secret.fromSecretsManager(oidcSecret),
        DB_USER: ecs.Secret.fromSecretsManager(database.secret!, 'username'),
        DB_PASSWORD: ecs.Secret.fromSecretsManager(database.secret!, 'password'),
      },
      logging: ecs.LogDrivers.awsLogs({ streamPrefix: 'gateway', logGroup: gatewayLogGroup }),
    });
    gatewayContainer.addPortMappings({ containerPort: 8080 });

    const adotConfig = [
      'extensions:',
      '  sigv4auth:',
      '    service: monitoring',
      `    region: ${this.region}`,
      'receivers:',
      '  otlp:',
      '    protocols:',
      '      http:',
      '        endpoint: 127.0.0.1:4318',
      'processors:',
      '  batch:',
      'exporters:',
      '  otlphttp:',
      `    metrics_endpoint: https://monitoring.${this.region}.amazonaws.com/v1/metrics`,
      '    auth:',
      '      authenticator: sigv4auth',
      'service:',
      '  extensions: [sigv4auth]',
      '  pipelines:',
      '    metrics:',
      '      receivers: [otlp]',
      '      processors: [batch]',
      '      exporters: [otlphttp]',
    ].join('\n');
    gatewayTaskDefinition.addContainer('otel-collector', {
      image: ecs.ContainerImage.fromRegistry(
        'public.ecr.aws/aws-observability/aws-otel-collector:v0.48.0',
      ),
      essential: false,
      environment: { AOT_CONFIG_CONTENT: adotConfig },
      logging: ecs.LogDrivers.awsLogs({ streamPrefix: 'otel', logGroup: gatewayLogGroup }),
      memoryReservationMiB: 128,
    });

    const loadBalancer = new elbv2.ApplicationLoadBalancer(this, 'LoadBalancer', {
      vpc,
      internetFacing: false,
      ipAddressType: elbv2.IpAddressType.IPV4,
      vpcSubnets: { subnets: appSubnets },
    });
    loadBalancer.setAttribute('idle_timeout.timeout_seconds', '3600');

    const gatewayService = new ecsPatterns.ApplicationLoadBalancedFargateService(this, 'Gateway', {
      cluster,
      serviceName: gatewayName,
      taskDefinition: gatewayTaskDefinition,
      desiredCount: props.gatewayTaskCount ?? 2,
      minHealthyPercent: 100,
      circuitBreaker: { rollback: true },
      loadBalancer,
      openListener: false,
      publicLoadBalancer: false,
      taskSubnets: { subnets: taskSubnets },
      securityGroups: [gatewayTaskSg],
      protocol: elbv2.ApplicationProtocol.HTTPS,
      certificate,
      sslPolicy: elbv2.SslPolicy.TLS13_RES,
      domainName: gatewayHost,
      domainZone: privateZone,
      healthCheckGracePeriod: cdk.Duration.seconds(120),
    });
    addTaskSecurityGroups(
      gatewayService.service,
      gatewayTaskSg,
      props.gatewayAdditionalSecurityGroups ?? [],
    );
    gatewayService.targetGroup.configureHealthCheck({ path: '/healthz', healthyHttpCodes: '200' });

    const ingressSg = props.ingressSecurityGroup ?? (props.ingressSecurityGroupId
      ? ec2.SecurityGroup.fromSecurityGroupId(
        this,
        'IngressSecurityGroup',
        props.ingressSecurityGroupId,
        { mutable: false },
      ) : undefined);
    if (ingressSg) {
      new ec2.CfnSecurityGroupIngress(this, 'PrivateAccessToAlbIngress', {
        groupId: loadBalancer.connections.securityGroups[0].securityGroupId,
        sourceSecurityGroupId: ingressSg.securityGroupId,
        ipProtocol: 'tcp',
        fromPort: 443,
        toPort: 443,
        description: 'private clients to ALB',
      });
    }
    if (props.ingressCidr) {
      loadBalancer.connections.allowFrom(
        ec2.Peer.ipv4(props.ingressCidr),
        ec2.Port.tcp(443),
        'private network to ALB',
      );
    }
    loadBalancer.connections.allowFrom(
      adminTaskSg,
      ec2.Port.tcp(443),
      'admin console backend to gateway listener',
    );

    const adminTaskRole = new iam.Role(this, 'AdminTaskRole', {
      assumedBy: new iam.ServicePrincipal('ecs-tasks.amazonaws.com'),
      description: 'Updates only the Claude Gateway ECS model allow-list',
    });
    const adminExecutionRole = executionRole(this, 'AdminExecutionRole');
    adminRepo.grantPull(adminExecutionRole);
    adminSessionSecret.grantRead(adminExecutionRole);

    const adminTaskDefinition = new ecs.FargateTaskDefinition(this, 'AdminTaskDefinition', {
      family: `${gatewayName}-admin`,
      cpu: 512,
      memoryLimitMiB: 1024,
      taskRole: adminTaskRole,
      executionRole: adminExecutionRole,
    });
    const adminContainer = adminTaskDefinition.addContainer('admin', {
      image: ecs.ContainerImage.fromEcrRepository(adminRepo, props.adminImageTag),
      environment: {
        PUBLIC_URL: adminPublicUrl,
        GATEWAY_BASE_URL: publicUrl,
        ADMIN_ROLE: adminRole,
        GATEWAY_CLUSTER: cluster.clusterName,
        GATEWAY_SERVICE: gatewayService.service.serviceName,
        GATEWAY_CONTAINER_NAME: gatewayContainer.containerName,
        MODEL_CATALOG_JSON: modelCatalogJson,
        AWS_REGION: this.region,
      },
      secrets: {
        SESSION_SECRET_KEY: ecs.Secret.fromSecretsManager(adminSessionSecret),
      },
      logging: ecs.LogDrivers.awsLogs({ streamPrefix: 'admin', logGroup: adminLogGroup }),
    });
    adminContainer.addPortMappings({ containerPort: 8080 });

    const adminService = new ecs.FargateService(this, 'AdminService', {
      cluster,
      serviceName: `${gatewayName}-admin`,
      taskDefinition: adminTaskDefinition,
      desiredCount: props.adminTaskCount ?? 1,
      minHealthyPercent: 100,
      circuitBreaker: { rollback: true },
      vpcSubnets: { subnets: taskSubnets },
      securityGroups: [adminTaskSg],
    });
    addTaskSecurityGroups(adminService, adminTaskSg, props.adminAdditionalSecurityGroups ?? []);
    const adminTargetGroup = new elbv2.ApplicationTargetGroup(this, 'AdminTargetGroup', {
      vpc,
      protocol: elbv2.ApplicationProtocol.HTTP,
      port: 8080,
      targetType: elbv2.TargetType.IP,
      healthCheck: { path: '/healthz', healthyHttpCodes: '200' },
      deregistrationDelay: cdk.Duration.seconds(30),
    });
    adminService.attachToApplicationTargetGroup(adminTargetGroup);
    adminTaskSg.connections.allowFrom(loadBalancer, ec2.Port.tcp(8080), 'ALB to admin console');
    gatewayService.listener.addTargetGroups('AdminHostRule', {
      priority: 10,
      conditions: [elbv2.ListenerCondition.hostHeaders([adminHost])],
      targetGroups: [adminTargetGroup],
    });
    new route53.ARecord(this, 'AdminAliasRecord', {
      zone: privateZone,
      recordName: adminHost,
      target: route53.RecordTarget.fromAlias(new route53Targets.LoadBalancerTarget(loadBalancer)),
    });

    adminTaskRole.addToPolicy(new iam.PolicyStatement({
      actions: ['ecs:DescribeServices', 'ecs:UpdateService'],
      resources: [gatewayService.service.serviceArn],
    }));
    adminTaskRole.addToPolicy(new iam.PolicyStatement({
      actions: ['ecs:DescribeTaskDefinition'],
      resources: ['*'],
    }));
    adminTaskRole.addToPolicy(new iam.PolicyStatement({
      actions: ['ecs:RegisterTaskDefinition'],
      resources: [
        `arn:${this.partition}:ecs:${this.region}:${this.account}:task-definition/${gatewayFamily}:*`,
      ],
    }));
    adminTaskRole.addToPolicy(new iam.PolicyStatement({
      actions: ['iam:PassRole'],
      resources: [gatewayTaskRole.roleArn, gatewayExecutionRole.roleArn],
      conditions: { StringEquals: { 'iam:PassedToService': 'ecs-tasks.amazonaws.com' } },
    }));

    new cdk.CfnOutput(this, 'GatewayUrl', { value: publicUrl });
    new cdk.CfnOutput(this, 'AdminUrl', { value: adminPublicUrl });
    new cdk.CfnOutput(this, 'OAuthRedirectUri', { value: `${publicUrl}/oauth/callback` });
    new cdk.CfnOutput(this, 'OidcSecretName', { value: oidcSecret.secretName });
    new cdk.CfnOutput(this, 'GatewayTaskDefinitionArn', {
      value: gatewayTaskDefinition.taskDefinitionArn,
    });
    new cdk.CfnOutput(this, 'GatewayTaskRoleArn', { value: gatewayTaskRole.roleArn });
    new cdk.CfnOutput(this, 'RdsEndpoint', { value: database.dbInstanceEndpointAddress });
  }
}

function generatedSecret(
  scope: Construct,
  id: string,
  secretName: string,
  passwordLength: number,
): secretsmanager.Secret {
  return new secretsmanager.Secret(scope, id, {
    secretName,
    generateSecretString: { passwordLength, excludePunctuation: true },
  });
}

function executionRole(scope: Construct, id: string): iam.Role {
  return new iam.Role(scope, id, {
    assumedBy: new iam.ServicePrincipal('ecs-tasks.amazonaws.com'),
    managedPolicies: [
      iam.ManagedPolicy.fromAwsManagedPolicyName('service-role/AmazonECSTaskExecutionRolePolicy'),
    ],
  });
}

function validateModels(models: GatewayModel[], enabledModelIds: string[]): void {
  if (!models.length) {
    throw new Error('The curated model catalog cannot be empty.');
  }
  const ids = new Set<string>();
  for (const model of models) {
    if (ids.has(model.gatewayId)) {
      throw new Error(`Duplicate gateway model ID: ${model.gatewayId}`);
    }
    if (!model.profileId.startsWith('au.anthropic.')) {
      throw new Error(`Model ${model.gatewayId} must use an au.anthropic.* profile.`);
    }
    ids.add(model.gatewayId);
  }
  if (!enabledModelIds.length) {
    throw new Error('At least one model must be enabled.');
  }
  for (const enabled of enabledModelIds) {
    if (!ids.has(enabled)) {
      throw new Error(`Enabled model ${enabled} is outside the curated catalog.`);
    }
  }
}

function flowList(values: string[]): string {
  return `[${values.join(', ')}]`;
}

function hostname(url: string, name: string): string {
  let parsed: URL;
  try {
    parsed = new URL(url);
  } catch {
    throw new Error(`${name} must be a valid https URL.`);
  }
  if (parsed.protocol !== 'https:' || parsed.pathname !== '/' || parsed.search || parsed.hash) {
    throw new Error(`${name} must be an https origin without a path, query, or fragment.`);
  }
  return parsed.hostname;
}

function req(value: string | undefined, name: string): string {
  if (!value) {
    throw new Error(`Missing required deployment input: ${name}`);
  }
  return value;
}

function reqList(value: string[] | undefined, name: string, minimum: number): string[] {
  if (!value || value.length < minimum) {
    throw new Error(`Deployment input ${name} requires at least ${minimum} values.`);
  }
  return value;
}

function importedVpc(scope: Construct, props: GatewayStackProps): ec2.IVpc {
  return ec2.Vpc.fromVpcAttributes(scope, 'Vpc', {
    vpcId: req(props.vpcId, 'vpcId'),
    vpcCidrBlock: req(props.vpcCidr, 'vpcCidr'),
    availabilityZones: reqList(props.availabilityZones, 'availabilityZones', 2),
  });
}

function importedSubnets(
  scope: Construct,
  idPrefix: string,
  subnetIds: string[] | undefined,
  availabilityZones: string[] | undefined,
): ec2.ISubnet[] {
  const ids = reqList(subnetIds, `${idPrefix[0].toLowerCase()}${idPrefix.slice(1)}Ids`, 2);
  const zones = reqList(availabilityZones, 'availabilityZones', 2);
  return ids.map((subnetId, index) => ec2.Subnet.fromSubnetAttributes(
    scope,
    `${idPrefix}${index + 1}`,
    { subnetId, availabilityZone: zones[index] },
  ));
}

function addTaskSecurityGroups(
  service: ecs.FargateService,
  primary: ec2.ISecurityGroup,
  additional: ec2.ISecurityGroup[],
): void {
  if (!additional.length) return;
  const cfnService = service.node.defaultChild as ecs.CfnService;
  cfnService.addPropertyOverride(
    'NetworkConfiguration.AwsvpcConfiguration.SecurityGroups',
    [primary.securityGroupId, ...additional.map((securityGroup) => securityGroup.securityGroupId)],
  );
}
