#!/usr/bin/env bash
# Package the self-contained Windows executable and run the portable tests.
set -euo pipefail
cd "$(dirname "$0")"
if [ -x "$HOME/.dotnet/dotnet" ]; then export DOTNET_ROOT="$HOME/.dotnet" PATH="$HOME/.dotnet:$PATH"; fi
export DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1
VERSION=$(sed -n 's/.*<Version>\([^<]*\)<\/Version>.*/\1/p' EarHop/EarHop.csproj)
test -n "$VERSION"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
dotnet run --project EarHop.Tests -c Release
dotnet publish EarHop -c Release -o "$stage"
mkdir -p ../dist
cp "$stage/EarHop.exe" "../dist/EarHop-Windows-$VERSION.exe"
echo "Built $(cd ../dist && pwd)/EarHop-Windows-$VERSION.exe"
