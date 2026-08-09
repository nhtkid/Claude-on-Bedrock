#!/usr/bin/env node
// Select non-overlapping /24 networks inside a VPC for complete subnet tiers.

const [vpcCidr, rawCount, existingCsv = ''] = process.argv.slice(2);
const count = Number.parseInt(rawCount, 10);
if (!vpcCidr || !Number.isInteger(count) || count < 1) {
  process.stderr.write('Usage: find-free-subnet-cidrs.js VPC_CIDR COUNT [EXISTING_CIDRS]\n');
  process.exit(2);
}

function ipv4(value) {
  const octets = value.split('.').map((part) => Number.parseInt(part, 10));
  if (octets.length !== 4 || octets.some((part) => !Number.isInteger(part) || part < 0 || part > 255)) {
    throw new Error(`Invalid IPv4 address: ${value}`);
  }
  return (((octets[0] * 256 + octets[1]) * 256 + octets[2]) * 256 + octets[3]) >>> 0;
}

function range(cidr) {
  const [address, rawPrefix] = cidr.split('/');
  const prefix = Number.parseInt(rawPrefix, 10);
  if (!Number.isInteger(prefix) || prefix < 0 || prefix > 32) throw new Error(`Invalid CIDR: ${cidr}`);
  const size = 2 ** (32 - prefix);
  const start = Math.floor(ipv4(address) / size) * size;
  return { start, end: start + size - 1, prefix };
}

function format(value) {
  return [24, 16, 8, 0].map((shift) => (value >>> shift) & 255).join('.');
}

try {
  const vpc = range(vpcCidr);
  if (vpc.prefix > 24) throw new Error(`${vpcCidr} is too small for /24 subnet tiers.`);
  const occupied = existingCsv.split(',').filter(Boolean).map(range);
  const selected = [];
  for (let start = vpc.start; start + 255 <= vpc.end && selected.length < count; start += 256) {
    const end = start + 255;
    if (occupied.every((item) => end < item.start || start > item.end)) selected.push(`${format(start)}/24`);
  }
  if (selected.length !== count) throw new Error(`${vpcCidr} has only ${selected.length} free /24 ranges; ${count} are required.`);
  process.stdout.write(selected.join(','));
} catch (error) {
  process.stderr.write(`ERROR: ${error.message}\n`);
  process.exit(1);
}
