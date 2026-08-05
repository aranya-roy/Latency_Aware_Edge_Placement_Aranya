#!/usr/bin/env bash
set -e
echo "==> Tearing down existing containerlab deployment..."
cd ~/edge-game-placement/topology && ./down.sh --clean 2>/dev/null || true
docker rm -f mcseed 2>/dev/null || true

echo "==> Booting seed server in CUSTOM mode..."
docker run -d --name mcseed -p 25565:25565 -v mcseed_vol:/data \
  -e EULA=TRUE -e TYPE=CUSTOM -e CUSTOM_SERVER=/data/paper-1.21.4-232.jar -e ONLINE_MODE=FALSE \
  itzg/minecraft-server

echo "==> Waiting for seed server world generation to finish (~1-2 minutes)..."
until docker exec mcseed mc-monitor status --host 127.0.0.1 >/dev/null 2>&1; do
  sleep 5
  echo -n "."
done
echo ""
echo "==> World generation complete! Applying experiment configuration..."
docker exec mcseed sh -c "sed -i 's/^max-players=.*/max-players=100/' /data/server.properties"
docker exec mcseed sh -c "sed -i 's/connection-throttle:.*/connection-throttle: -1/' /data/bukkit.yml"
docker restart mcseed

echo "==> Waiting for server to reboot..."
until docker exec mcseed mc-monitor status --host 127.0.0.1 >/dev/null 2>&1; do
  sleep 3
  echo -n "."
done
echo ""

echo "==> Granting admin privileges to all 40 synthetic bots..."
for i in {0..39}; do
  docker exec mcseed rcon-cli op bot$i >/dev/null 2>&1 || true
done

echo "==> Exporting golden server data to topology nodes..."
cd ~/edge-game-placement/topology
./prepare.sh mcseed_vol

echo "==> Cleaning up seed container..."
docker rm -f mcseed
echo "==> Golden baseline setup complete!"
