#!/usr/bin/env bash
set -euo pipefail
source "$(dirname "$0")/common.sh"
[[ $# -eq 2 ]] || die "Usage: publish-sample.sh local-feed package-version (after real port)"
feed="$(realpath "$1")"; version="$2"
[[ -d "$feed" ]] || die "Feed missing"
[[ "$version" =~ ^[A-Za-z0-9.+-]+$ ]] || die "Invalid version"
dotnet="${DOTNET_EXE:-$REPO/.dotnet/dotnet}"
[[ -x "$dotnet" ]] || die "Set DOTNET_EXE to the .NET 10 SDK executable"
# Flat feed, exact package IDs as defined in the task.
for id in ArmV6.ILCompiler "ArmV6.ILCompiler.Host.$(host_rid)" ArmV6.Runtime.NativeAOT.linux-armv6; do
  [[ -f "$feed/$id.$version.nupkg" ]] || die "Missing $id.$version.nupkg (port not ready)"
done
out="$(mktemp -d "$WORK/publish-$(host_rid).XXXXXX")"
cp "$KIT/sample/"* "$out/"
python3 - "$out/ArmV6Sample.csproj" "$version" "$out/NuGet.Config" "$feed" <<'PY'
import sys, xml.etree.ElementTree as ET
p, version, config, feed = sys.argv[1:]
t = ET.parse(p)
ET.SubElement(ET.SubElement(t.getroot(), 'ItemGroup'), 'PackageReference', Include='ArmV6.ILCompiler', Version=version)
t.write(p, encoding='unicode')
root = ET.Element('configuration')
sources = ET.SubElement(root, 'packageSources')
ET.SubElement(sources, 'clear')
ET.SubElement(sources, 'add', key='armv6', value=feed)
ET.SubElement(sources, 'add', key='nuget.org', value='https://api.nuget.org/v3/index.json')
mapping = ET.SubElement(root, 'packageSourceMapping')
ET.SubElement(ET.SubElement(mapping, 'packageSource', key='armv6'), 'package', pattern='ArmV6.*')
ET.SubElement(ET.SubElement(mapping, 'packageSource', key='nuget.org'), 'package', pattern='*')
ET.ElementTree(root).write(config, encoding='unicode')
PY
export NUGET_PACKAGES="$out/packages"
cd "$out"
log_run "publish-$(host_rid)" "$dotnet" publish -c Release -r linux-armv6 -p:PublishAot=true -p:RestoreConfigFile="$out/NuGet.Config" -bl:"$out/publish.binlog"
"$KIT/scripts/test-target.sh" "$out/bin/Release/net10.0/linux-armv6/publish/ArmV6Sample"
