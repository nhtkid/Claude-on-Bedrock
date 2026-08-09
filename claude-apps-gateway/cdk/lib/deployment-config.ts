import * as cdk from 'aws-cdk-lib';

export type DeploymentMode = 'express' | 'advanced';
export type ResourceMode = 'create' | 'import';
export type NatMode = 'single' | 'per-az';
export type PlacementMode = 'single' | 'per-az';
export type CertificateMode = 'request-public' | 'import' | 'private';

export interface ImportedNetworkConfig {
  readonly vpcId: string;
  readonly vpcCidr: string;
  readonly availabilityZones: string[];
  readonly publicSubnetIds: string[];
  readonly publicSubnetRouteTableIds: string[];
  readonly appSubnetIds: string[];
  readonly appSubnetRouteTableIds: string[];
  readonly dbSubnetIds: string[];
  readonly dbSubnetRouteTableIds: string[];
}

export interface DeploymentConfig {
  readonly deploymentId: string;
  readonly mode: DeploymentMode;
  readonly region: string;
  readonly gatewayName: string;
  /** @deprecated compatibility alias for vpcMode */
  readonly networkMode: ResourceMode;
  readonly vpcMode: ResourceMode;
  readonly subnetMode: ResourceMode;
  readonly egressMode: ResourceMode;
  readonly vpcCidr: string;
  readonly azCount: number;
  readonly natMode: NatMode;
  readonly importedNetwork?: ImportedNetworkConfig;
  readonly internetGatewayId?: string;
  readonly importedEgressTargets: string[];
  readonly createdSubnetCidrs: string[];
  readonly vpnMode: ResourceMode;
  readonly vpnAssociationMode: PlacementMode;
  readonly vpnClientCidr: string;
  readonly vpnServerCertificateArn?: string;
  readonly vpnClientCertificateArn?: string;
  readonly importedVpnEndpointId?: string;
  readonly ingressSecurityGroupId?: string;
  readonly ingressCidr?: string;
  readonly endpointMode: ResourceMode;
  readonly endpointPlacement: PlacementMode;
  readonly importedEndpointIds: string[];
  readonly endpointClientSecurityGroupId?: string;
  readonly dnsMode: ResourceMode;
  readonly privateZoneName: string;
  readonly privateZoneId?: string;
  readonly certificateMode: CertificateMode;
  readonly certificateArn?: string;
  readonly publicZoneName?: string;
  readonly publicZoneId?: string;
  readonly gatewayHostname: string;
  readonly adminHostname: string;
  readonly gatewayTaskCount: number;
  readonly adminTaskCount: number;
  readonly rdsMultiAz: boolean;
  readonly retainData: boolean;
  readonly imageReady: boolean;
  readonly imageTag: string;
  readonly adminImageTag: string;
  readonly claudeVersion: string;
  readonly enabledModelIds?: string[];
  readonly adminRole: string;
}

export function deploymentConfigFromApp(app: cdk.App): DeploymentConfig {
  const get = (key: string): string | undefined => {
    const value = app.node.tryGetContext(key);
    return value === undefined || value === null || value === '' ? undefined : String(value);
  };
  const csv = (key: string): string[] =>
    (get(key) ?? '').split(',').map((item) => item.trim()).filter(Boolean);
  const integer = (key: string, fallback: number): number => {
    const raw = get(key);
    if (!raw) return fallback;
    const parsed = Number.parseInt(raw, 10);
    if (!Number.isInteger(parsed)) throw new Error(`${key} must be an integer.`);
    return parsed;
  };
  const bool = (key: string, fallback: boolean): boolean => {
    const raw = get(key);
    if (!raw) return fallback;
    if (raw !== 'true' && raw !== 'false') throw new Error(`${key} must be true or false.`);
    return raw === 'true';
  };

  const mode = (get('deploymentMode') ?? 'express') as DeploymentMode;
  const legacyNetworkMode = get('networkMode') as ResourceMode | undefined;
  const vpcMode = (get('vpcMode') ?? legacyNetworkMode ?? (mode === 'express' ? 'create' : 'import')) as ResourceMode;
  const subnetMode = (get('subnetMode') ?? legacyNetworkMode ?? vpcMode) as ResourceMode;
  const egressMode = (get('egressMode') ?? legacyNetworkMode ?? vpcMode) as ResourceMode;
  const region = get('region') ?? process.env.CDK_DEFAULT_REGION ?? 'ap-southeast-2';
  const azCount = integer('azCount', 2);
  const gatewayName = get('gatewayName') ?? 'claude-gateway';
  const privateZoneName = get('zoneName') ?? 'claude.internal';
  const importedNetwork = vpcMode === 'import' ? {
    vpcId: required(get('vpcId'), 'vpcId'),
    vpcCidr: required(get('vpcCidr'), 'vpcCidr'),
    availabilityZones: csv('availabilityZones'),
    publicSubnetIds: csv('publicSubnetIds'),
    publicSubnetRouteTableIds: csv('publicSubnetRouteTableIds'),
    appSubnetIds: csv('appSubnetIds'),
    appSubnetRouteTableIds: csv('appSubnetRouteTableIds'),
    dbSubnetIds: csv('dbSubnetIds'),
    dbSubnetRouteTableIds: csv('dbSubnetRouteTableIds'),
  } : undefined;

  const config: DeploymentConfig = {
    deploymentId: get('deploymentId') ?? 'local-synth',
    mode,
    region,
    gatewayName,
    networkMode: vpcMode,
    vpcMode,
    subnetMode,
    egressMode,
    vpcCidr: get('vpcCidr') ?? '10.72.0.0/20',
    azCount,
    natMode: (get('natMode') ?? 'single') as NatMode,
    importedNetwork,
    internetGatewayId: get('internetGatewayId'),
    importedEgressTargets: csv('importedEgressTargets'),
    createdSubnetCidrs: csv('createdSubnetCidrs'),
    vpnMode: (get('vpnMode') ?? (mode === 'express' ? 'create' : 'import')) as ResourceMode,
    vpnAssociationMode: (get('vpnAssociationMode') ?? 'single') as PlacementMode,
    vpnClientCidr: get('vpnClientCidr') ?? '10.73.0.0/22',
    vpnServerCertificateArn: get('vpnServerCertificateArn'),
    vpnClientCertificateArn: get('vpnClientCertificateArn'),
    importedVpnEndpointId: get('importedVpnEndpointId'),
    ingressSecurityGroupId: get('ingressSecurityGroupId'),
    ingressCidr: get('ingressCidr'),
    endpointMode: (get('endpointMode') ?? (mode === 'express' ? 'create' : 'import')) as ResourceMode,
    endpointPlacement: (get('endpointPlacement') ?? 'single') as PlacementMode,
    importedEndpointIds: csv('importedEndpointIds'),
    endpointClientSecurityGroupId: get('endpointClientSecurityGroupId'),
    dnsMode: (get('dnsMode') ?? 'create') as ResourceMode,
    privateZoneName,
    privateZoneId: get('zoneId'),
    certificateMode: (get('certificateMode') ?? 'request-public') as CertificateMode,
    certificateArn: get('certArn'),
    publicZoneName: get('publicZoneName'),
    publicZoneId: get('publicZoneId'),
    gatewayHostname: get('gatewayHostname') ?? `gateway.${privateZoneName}`,
    adminHostname: get('adminHostname') ?? `admin.${privateZoneName}`,
    gatewayTaskCount: integer('gatewayTaskCount', mode === 'express' ? 1 : 2),
    adminTaskCount: integer('adminTaskCount', 1),
    rdsMultiAz: bool('rdsMultiAz', false),
    retainData: bool('retainData', false),
    imageReady: bool('imageReady', true),
    imageTag: get('imageTag') ?? get('claudeVersion') ?? '2.1.218',
    adminImageTag: get('adminImageTag') ?? 'admin-unbuilt',
    claudeVersion: get('claudeVersion') ?? '2.1.218',
    enabledModelIds: csv('enabledModelIds').length ? csv('enabledModelIds') : undefined,
    adminRole: get('adminRole') ?? 'ClaudeGateway.Admin',
  };
  validateDeploymentConfig(config);
  return config;
}

export function validateDeploymentConfig(config: DeploymentConfig): void {
  enumValue(config.mode, ['express', 'advanced'], 'deploymentMode');
  enumValue(config.networkMode, ['create', 'import'], 'networkMode');
  enumValue(config.vpcMode, ['create', 'import'], 'vpcMode');
  enumValue(config.subnetMode, ['create', 'import'], 'subnetMode');
  enumValue(config.egressMode, ['create', 'import'], 'egressMode');
  enumValue(config.natMode, ['single', 'per-az'], 'natMode');
  enumValue(config.vpnMode, ['create', 'import'], 'vpnMode');
  enumValue(config.vpnAssociationMode, ['single', 'per-az'], 'vpnAssociationMode');
  enumValue(config.endpointMode, ['create', 'import'], 'endpointMode');
  enumValue(config.endpointPlacement, ['single', 'per-az'], 'endpointPlacement');
  enumValue(config.dnsMode, ['create', 'import'], 'dnsMode');
  enumValue(config.certificateMode, ['request-public', 'import', 'private'], 'certificateMode');
  if (config.region !== 'ap-southeast-2') {
    throw new Error('This deployment currently supports ap-southeast-2 so AU inference-profile restrictions stay aligned.');
  }
  if (config.azCount < 2) {
    throw new Error('azCount must be at least 2 because both ALB and the RDS DB subnet group require two Availability Zones.');
  }
  if (config.mode === 'express') {
    const invalid = [
      config.azCount !== 2 && 'azCount=2',
      config.vpcMode !== 'create' && 'vpcMode=create',
      config.subnetMode !== 'create' && 'subnetMode=create',
      config.egressMode !== 'create' && 'egressMode=create',
      config.natMode !== 'single' && 'natMode=single',
      config.vpnMode !== 'create' && 'vpnMode=create',
      config.vpnAssociationMode !== 'single' && 'vpnAssociationMode=single',
      config.endpointMode !== 'create' && 'endpointMode=create',
      config.endpointPlacement !== 'single' && 'endpointPlacement=single',
      config.gatewayTaskCount !== 1 && 'gatewayTaskCount=1',
      config.adminTaskCount !== 1 && 'adminTaskCount=1',
      config.rdsMultiAz && 'rdsMultiAz=false',
    ].filter(Boolean);
    if (invalid.length) throw new Error(`Express mode requires ${invalid.join(', ')}.`);
  }
  if (config.vpcMode === 'create' && (config.subnetMode !== 'create' || config.egressMode !== 'create')) {
    throw new Error('A newly created VPC must also create its complete subnet and egress families.');
  }
  if (config.gatewayTaskCount < 1 || config.adminTaskCount < 1) {
    throw new Error('Gateway and admin task counts must be at least 1.');
  }
  if (config.vpcMode === 'import') {
    const imported = required(config.importedNetwork, 'importedNetwork');
    completeFamily(imported.availabilityZones, config.azCount, 'availabilityZones');
    if (config.subnetMode === 'import') {
      for (const [name, values] of Object.entries({
        publicSubnetIds: imported.publicSubnetIds,
        publicSubnetRouteTableIds: imported.publicSubnetRouteTableIds,
        appSubnetIds: imported.appSubnetIds,
        appSubnetRouteTableIds: imported.appSubnetRouteTableIds,
        dbSubnetIds: imported.dbSubnetIds,
        dbSubnetRouteTableIds: imported.dbSubnetRouteTableIds,
      })) {
        completeFamily(values, config.azCount, name);
      }
      const allSubnetIds = [
        ...imported.publicSubnetIds,
        ...imported.appSubnetIds,
        ...imported.dbSubnetIds,
      ];
      if (new Set(allSubnetIds).size !== allSubnetIds.length) {
        throw new Error('Imported public, application, and database subnet families must not share members.');
      }
    }
  }
  if (config.egressMode === 'import' && config.subnetMode === 'create') {
    if (config.importedEgressTargets.length !== 1
        && config.importedEgressTargets.length !== config.azCount) {
      throw new Error(`importedEgressTargets must contain 1 or ${config.azCount} complete-family targets.`);
    }
    required(config.internetGatewayId, 'internetGatewayId');
  }
  if (config.vpcMode === 'import' && config.subnetMode === 'create') {
    completeFamily(config.createdSubnetCidrs, config.azCount * 3, 'createdSubnetCidrs');
    for (const subnetCidr of config.createdSubnetCidrs) {
      if (!isIpv4CidrWithin(subnetCidr, config.vpcCidr, 24)) {
        throw new Error(`Created subnet ${subnetCidr} must be a /24 inside ${config.vpcCidr}.`);
      }
    }
  }
  if (config.vpnMode === 'create') {
    required(config.vpnServerCertificateArn, 'vpnServerCertificateArn');
    required(config.vpnClientCertificateArn, 'vpnClientCertificateArn');
  } else if (!config.ingressSecurityGroupId && !config.ingressCidr) {
    throw new Error('Imported private access requires ingressSecurityGroupId or ingressCidr.');
  }
  if (config.dnsMode === 'import') required(config.privateZoneId, 'zoneId');
  if (config.endpointMode === 'import') completeFamily(config.importedEndpointIds, 8, 'importedEndpointIds');
  if (config.vpnMode === 'import') required(config.importedVpnEndpointId, 'importedVpnEndpointId');
  if (config.certificateMode === 'request-public') {
    required(config.publicZoneName, 'publicZoneName');
    required(config.publicZoneId, 'publicZoneId');
  } else {
    required(config.certificateArn, 'certArn');
  }
  if (!isHostnameWithin(config.gatewayHostname, config.privateZoneName)
      || !isHostnameWithin(config.adminHostname, config.privateZoneName)) {
    throw new Error('Gateway and admin hostnames must be inside the selected private hosted zone.');
  }
  if (config.gatewayHostname === config.adminHostname) {
    throw new Error('Gateway and admin hostnames must be different.');
  }
}

function completeFamily(values: string[], expected: number, name: string): void {
  if (values.length !== expected) {
    throw new Error(`${name} must contain exactly ${expected} values; import the complete selected-AZ family or create it.`);
  }
  if (new Set(values).size !== values.length) throw new Error(`${name} contains duplicate values.`);
}

function isHostnameWithin(hostname: string, zone: string): boolean {
  return hostname === zone || hostname.endsWith(`.${zone}`);
}

function isIpv4CidrWithin(candidate: string, parent: string, requiredPrefix: number): boolean {
  const parsedCandidate = ipv4CidrRange(candidate);
  const parsedParent = ipv4CidrRange(parent);
  return parsedCandidate !== undefined && parsedParent !== undefined
    && parsedCandidate.prefix === requiredPrefix
    && parsedCandidate.start >= parsedParent.start
    && parsedCandidate.end <= parsedParent.end;
}

function ipv4CidrRange(cidr: string): { start: number; end: number; prefix: number } | undefined {
  const [address, rawPrefix] = cidr.split('/');
  const prefix = Number.parseInt(rawPrefix, 10);
  const octets = address?.split('.').map((part) => Number.parseInt(part, 10)) ?? [];
  if (!Number.isInteger(prefix) || prefix < 0 || prefix > 32 || octets.length !== 4
      || octets.some((part) => !Number.isInteger(part) || part < 0 || part > 255)) return undefined;
  const value = (((octets[0] * 256 + octets[1]) * 256 + octets[2]) * 256 + octets[3]) >>> 0;
  const size = 2 ** (32 - prefix);
  const start = Math.floor(value / size) * size;
  return { start, end: start + size - 1, prefix };
}

function enumValue(value: string, allowed: string[], name: string): void {
  if (!allowed.includes(value)) throw new Error(`${name} must be one of: ${allowed.join(', ')}.`);
}

function required<T>(value: T | undefined, name: string): T {
  if (value === undefined || value === '') throw new Error(`Missing required deployment input: ${name}`);
  return value;
}
