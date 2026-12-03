#!/bin/bash

SERVICE=audiobookshelf

BACKUP_DIR="/mnt/backups/$SERVICE"
CONFIG_DIR="/usr/share/audiobookshelf"
RETENTION_DAYS=30

mkdir -p $BACKUP_DIR

systemctl stop $SERVICE
tar -czf "$BACKUP_DIR/$SERVICE-$(date +%Y%m%d-%H%M).tar.gz" "$CONFIG_DIR"
systemctl start $SERVICE

# Clean old backups:
find $BACKUP_DIR -name "$SERVICE-*.tar.gz" -mtime +$RETENTION_DAYS -delete

echo "Backup completed: $(date)"

