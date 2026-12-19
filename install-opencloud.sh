#!/bin/bash

#Downloaded file is an Executable, perhaps the shar256 should be checked!
CURRENTFILE="opencloud-9.3.0-linux-arm64"
CURRENTLINK="https://github.com/opencloud-eu/opencloud/releases/download/v9.3.0/$CURRENTFILE"

if [[ $EUID -ne 0 ]]; then
   echo "This script must be run as root" 
   exit 1
fi

echo "Opencloud Installation Script."
apt install -y wget nano nginx

mkdir -p /var/lib/opencloud

useradd -r -s /usr/sbin/nologin -d /var/lib/opencloud opencloud

chown -R opencloud:opencloud /var/lib/opencloud

#FOR External NAS
#If using /etc/fstab
## your_nas_ip:/mnt/tank_nvme/opencloud  /mnt/opencloud  nfs4  rw,noatime,nofail,_netdev,x-systemd.automount,x-systemd.device-timeout=10s  0  0
## systemctl daemon-reload
## systemctl restart mnt-opencloud.automount || true
## ls /mnt/opencloud
## mount | grep /mnt/opencloud
## -u opencloud bash -lc 'touch /mnt/opencloud/.oc-write && ls -l /mnt/opencloud/.oc-write && rm -f /mnt/opencloud/.oc-write'

install-opencloud() {
    pwd=$(pwd)
    cd /tmp
    wget -q "$CURRENTLINK"
    if [[ "$?" == "0" ]]; then
        echo "Download success."
        mv -f "$CURRENTFILE" /usr/local/bin/opencloud
        chmod +x /usr/local/bin/opencloud
        /usr/local/bin/opencloud --version
    else
	echo "Download failed. Exiting."
    fi
    cd "$pwd"
}
install-opencloud

mkdir -p /etc/opencloud /var/log/opencloud /srv/opencloud/data
chown -R opencloud:opencloud /etc/opencloud /var/log/opencloud /srv/opencloud/data

cat << EOF > /etc/opencloud/.env
# Core paths
OC_CONFIG_DIR=/etc/opencloud
# Some builds use OC_BASE_DATA_PATH, others OC_DATA_DIR;
# set BOTH to be safe. They should point to the NAS base path.
OC_BASE_DATA_PATH=/srv/opencloud/data
OC_DATA_DIR=/srv/opencloud/data

# External URL & behavior
OC_URL=https://your-domain.com
OC_INSECURE=true
PROXY_TLS=false
PROXY_HTTP_ADDR=127.0.0.1:9200
PROXY_ENABLE_BASIC_AUTH=false

# Logging (file logging is optional; journal works too)
OC_LOG_LEVEL=warning
OC_LOG_FILE=/var/log/opencloud/opencloud.log

# Demo content
IDM_CREATE_DEMO_USERS=false

EOF

chown root:root /etc/opencloud/.env
chmod 600 /etc/opencloud/.env

#Do not create a yml file, allow opencloud init to create.
#cat << EOF > /etc/opencloud/opencloud.yaml
#storage:
#  data: "/srv/opencloud/data"
#EOF

#Let opencloud init create the directories
#sudo -u opencloud bash -lc 'mkdir -p /srv/opencloud/data/{idm,idp,nats,proxy,search,storage,thumbnails}'
#sudo -u opencloud bash -lc 'mkdir -p /srv/opencloud/data/storage/users/{nodes,uploads,trash,indexes}'

cat << EOF > /etc/systemd/system/opencloud.service
[Unit]
Description=OpenCloud service
#After=network-online.target mnt-opencloud.mount
#Requires=network-online.target mnt-opencloud.mount
After=network-online.target
Requires=network-online.target

[Service]
Type=simple
User=opencloud
Group=opencloud
EnvironmentFile=/etc/opencloud/.env

#Initial Config here, with correct permissions
#On Subsequent times this will fail, or comment out.
ExecStartPre=-/usr/local/bin/opencloud init --insecure true --admin-password VerySecret --config-path /etc/opencloud
ExecStart=/usr/local/bin/opencloud server
Restart=always
RestartSec=5s
# Working dir for any relative paths
WorkingDirectory=/var/lib/opencloud

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable opencloud

systemctl status opencloud --no-pager
echo "Opencloud is intentionally not yet started..."

#In case Nginx is not installed yet
mkdir -p /etc/nginx/sites-available/
mkdir -p /etc/nginx/sites-enabled/
mkdir -p /etc/nginx/ssl/

#NOTE: No variable expansion
cat << "EOF" > /etc/nginx/sites-available/opencloudproxy
server {
    listen          80;
    #listen          [::]:80;

    server_name     your-domain.com;
    return 301 https://$host$request_uri;
}

map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}

server {
    #Change as needed
    #listen              443 ssl http2 ; # http2 deprecated after 1.25
    listen              443 ssl;

    server_name         your-domain.com;

    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains; preload" always;
    # Increase max upload size (required for Tus — without this, uploads over 1 MB fail)
    client_max_body_size 10M;

    # Disable buffering - essential for SSE
    proxy_buffering off;
    proxy_request_buffering off;

    # Extend timeouts for long connections
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
    keepalive_requests 100000;
    keepalive_timeout  5m;

    # improves upload speed via TUS protocol
    http2_body_preread_size 512k;
    http2   on; #Needs 1.25+
    http2_max_concurrent_streams 512;

    # Prevent nginx from trying other upstreams
    proxy_next_upstream off;

    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
    ssl_certificate     /etc/nginx/ssl/fullchain;
    ssl_certificate_key /etc/nginx/ssl/key;

    location / {
       # Large uploads
        client_max_body_size 10G;
        proxy_set_header    Host                $host;
        proxy_set_header    X-Real-IP           $remote_addr;
        proxy_set_header    X-Forwarded-For     $proxy_add_x_forwarded_for;
        proxy_set_header    X-Forwarded-Proto   $scheme;
        proxy_set_header    X-Forwarded-Host    $http_host;
        proxy_http_version  1.1;  #Force 1.1 for pre v1.29.7
        proxy_set_header    Upgrade             $http_upgrade;
        #proxy_set_header    Connection          "upgrade";
        proxy_set_header    Connection          $connection_upgrade;
        proxy_pass          http://127.0.0.1:9200/;
    }
}
EOF

if [[ ! -f "/etc/nginx/sites-enabled/opencloudproxy"  ]]; then
    ln -s /etc/nginx/sites-available/opencloudproxy /etc/nginx/sites-enabled/opencloudproxy
fi

echo "Allow systemctl start opencloud to configure the first time."
echo "Subsequent starts this config command will silently fail."
echo "Or edit opencloud.service to comment out line."
echo "You can now start Opencloud with, systemctl start opencloud"
echo "Finished."
