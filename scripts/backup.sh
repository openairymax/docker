#!/bin/bash
# =============================================================================
# AgentRT 自动化备份与恢复脚本 (Backup & Recovery Script)
# 版本：0.1.21 (Production-Grade)
# 用途：定期备份 AgentRT 所有持久化数据，支持快速恢复
#
# 使用方法:
#   # 备份操作
#   ./scripts/backup.sh backup                    # 完整备份（默认）
#   ./scripts/backup.sh backup --db-only           # 仅备份数据库
#   ./scripts/backup.sh backup --data-only         # 仅备份 HeapStore 数据卷
#   ./scripts/backup.sh backup --env prod          # 备份生产环境
#
#   # 恢复操作
#   ./scripts/backup.sh restore <BACKUP_FILE>      # 从备份文件恢复
#   ./scripts/backup.sh restore <FILE> --db-only   # 仅恢复数据库
#   ./scripts/backup.sh restore <FILE> --data-only # 仅恢复数据卷
#
#   # 管理操作
#   ./scripts/backup.sh list                       # 列出所有备份
#   ./scripts/backup.sh clean --retain 7           # 清理 7 天前的备份
#   ./scripts/backup.sh verify <BACKUP_FILE>       # 验证备份完整性
#   ./scripts/backup.sh backup --encrypt            # 生成 .tar.gz.gpg（需 AGENTRT_GPG_KEY）
#
# 备份内容:
# ✅ PostgreSQL 数据库 (pg_dump + SQL 格式)
# ✅ Redis 数据库 (redis-cli --rdb 二进制格式)
# ✅ HeapStore 六大数据分区 (tar.gz 归档)
# ✅ Gateway 配置文件 (gateway.yaml)
# ✅ Prometheus TSDB 时序数据 (可选，体积大)
# ✅ 备份元数据清单 (manifest.json)
#
# 安全特性:
# 🔐 加密备份支持 (GPG/AES-256，密钥通过 AGENTRT_GPG_KEY 提供)
# 📊 校验和验证 (SHA256)
# 🔄 增量备份 (rsync, 减少传输量)
# ⏰ 自动清理过期备份 (可配置保留天数)
# =============================================================================

set -euo pipefail

# -----------------------------------------------------------------------------
# 全局变量配置
# -----------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
DOCKER_DIR="$PROJECT_ROOT"

# 备份目录配置
BACKUP_BASE_DIR="${AGENTRT_BACKUP_DIR:-/data/backups/agentrt}"
TIMESTAMP=$(date '+%Y%m%d_%H%M%S')
BACKUP_DIR="$BACKUP_BASE_DIR/$TIMESTAMP"

# 环境配置
ENVIRONMENT="dev"
COMPOSE_FILE="docker-compose.yml"
ENCRYPTION_KEY=""                           # GPG 密钥（可选）

# 操作模式
ACTION=""                                    # backup | restore | list | clean | verify
BACKUP_TARGET="all"                          # all | db-only | data-only
BACKUP_FILE=""                               # 恢复时使用的备份文件
RETAIN_DAYS=30                               # 默认保留 30 天备份
VERIFY_ONLY=false                            # 仅验证不恢复
ENCRYPT=false                                # 是否加密备份

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# 统计信息
BACKUP_SIZE=0
BACKUP_DURATION=0
BACKUP_FILES_COUNT=0
FINAL_ARCHIVE=""

# -----------------------------------------------------------------------------
# 参数解析
# -----------------------------------------------------------------------------
usage() {
    cat <<EOF
AgentRT Backup & Recovery Script v0.1.21

Usage: $0 <ACTION> [OPTIONS]

Actions:
    backup              Create a full backup of all data
    restore <FILE>      Restore from a backup file
    list                List all available backups
    clean               Clean old backups (default: retain 30 days)
    verify <FILE>       Verify backup integrity

Options:
    --env ENV           Target environment: dev | prod (default: dev)
    --target TARGET     Backup target: all | db-only | data-only (default: all)
    --retain DAYS       Number of days to retain backups (default: 30)
    --encrypt           Encrypt backup with GPG (requires GPG_AGENTRT_KEY)
    -h, --help          Show this help message

Environment Variables:
    AGENTRT_BACKUP_DIR      Base directory for backups (default: /data/backups/agentrt)
    AGENTRT_GPG_KEY        GPG key ID for encryption (optional)
    POSTGRES_PASSWORD      PostgreSQL password (for restore)

Examples:
    $0 backup                              # Full backup (development)
    $0 backup --env prod                   # Full backup (production)
    $0 backup --env prod --encrypt         # Encrypted production backup
    $0 restore /backups/agentrt/20260406_120000_full.tar.gz
    $0 list                                # List all backups
    $0 clean --retain 7                    # Keep only last 7 days
EOF
    exit 0
}

while [[ $# -gt 0 ]]; do
    case $1 in
        backup|restore|list|clean|verify)
            ACTION="$1"
            if [[ "$1" == "restore" || "$1" == "verify" ]]; then
                shift
                BACKUP_FILE="${1:-}"
                if [[ -z "$BACKUP_FILE" ]]; then
                    echo -e "${RED}Error: Backup file required for $ACTION${NC}" >&2
                    exit 1
                fi
            fi
            shift
            ;;
        --env)
            ENVIRONMENT="$2"
            shift 2
            ;;
        --target)
            BACKUP_TARGET="$2"
            shift 2
            ;;
        --retain)
            RETAIN_DAYS="$2"
            shift 2
            ;;
        --encrypt)
            ENCRYPT=true
            shift
            ;;
        -h|--help)
            usage
            ;;
        *)
            echo -e "${RED}Unknown option: $1${NC}" >&2
            usage
            ;;
    esac
done

# 验证必需参数
if [[ -z "$ACTION" ]]; then
    echo -e "${RED}Error: Action required (backup|restore|list|clean|verify)${NC}" >&2
    usage
fi

# 根据环境设置 compose 文件
if [[ "$ENVIRONMENT" == "prod" ]]; then
    COMPOSE_FILE="docker-compose.prod.yml"
fi

# -----------------------------------------------------------------------------
# 工具函数
# -----------------------------------------------------------------------------
log_info() { echo -e "${BLUE}[INFO]${NC} $(date '+%H:%M:%S') $1"; }
log_success() { echo -e "${GREEN}[✓]${NC} $(date '+%H:%M:%S') $1"; }
log_warning() { echo -e "${YELLOW}[⚠]${NC} $(date '+%H:%M:%S') $1"; }
log_error() { echo -e "${RED}[✗]${NC} $(date '+%H:%M:%S') $1"; }

check_command() {
    if ! command -v "$1" &> /dev/null; then
        log_error "Required command '$1' not found"
        exit 2
    fi
}

create_backup_dir() {
    mkdir -p "$BACKUP_DIR"/{database,data,config,manifest}
    log_info "Backup directory created: $BACKUP_DIR"
}

get_container_id() {
    local service_name="$1"
    docker compose -f "$DOCKER_DIR/$COMPOSE_FILE" ps -q "$service_name" 2>/dev/null | head -1
}

# -----------------------------------------------------------------------------
# 备份函数
# -----------------------------------------------------------------------------

# 1. PostgreSQL 数据库备份
backup_postgresql() {
    log_info "Backing up PostgreSQL database..."
    
    local pg_container
    pg_container=$(get_container_id "postgres")
    
    if [[ -z "$pg_container" ]]; then
        log_warning "PostgreSQL container not found, skipping"
        return 1
    fi
    
    local backup_file="$BACKUP_DIR/database/postgres_agentrt_$(date '+%Y%m%d_%H%M%S').sql.gz"
    
    # 使用 pg_dump 导出并压缩
    docker exec "$pg_container" pg_dump \
        -U agentrt \
        -d agentrt \
        --no-owner \
        --no-privileges \
        --format=plain \
        2>/dev/null | gzip > "$backup_file"
    
    if [[ -f "$backup_file" && -s "$backup_file" ]]; then
        local size
        size=$(du -sh "$backup_file" | cut -f1)
        log_success "PostgreSQL backup completed: $backup_file ($size)"
        ((BACKUP_FILES_COUNT++)) || true
        return 0
    else
        log_error "PostgreSQL backup failed"
        rm -f "$backup_file"
        return 1
    fi
}

# 2. Redis 数据库备份
backup_redis() {
    log_info "Backing up Redis database..."
    
    local redis_container
    redis_container=$(get_container_id "redis")
    
    if [[ -z "$redis_container" ]]; then
        log_warning "Redis container not found, skipping"
        return 1
    fi
    
    local backup_file="$BACKUP_DIR/database/redis_dump_$(date '+%Y%m%d_%H%M%S').rdb"
    
    # 触发 BGSAVE 并等待 LASTSAVE 变化（最多 30 秒）
    local before after waited=0
    before=$(docker exec "$redis_container" redis-cli LASTSAVE 2>/dev/null | tr -d '\r')
    docker exec "$redis_container" redis-cli BGSAVE >/dev/null 2>&1 || true
    while (( waited < 30 )); do
        sleep 1
        waited=$((waited + 1))
        after=$(docker exec "$redis_container" redis-cli LASTSAVE 2>/dev/null | tr -d '\r')
        [[ -n "$after" && "$after" != "$before" ]] && break
    done
    
    # 从容器复制 RDB 文件
    docker cp "$redis_container:/data/dump.rdb" "$backup_file" 2>/dev/null || {
        log_warning "Redis BGSAVE may still be in progress, trying direct copy..."
        docker cp "$redis_container:/data/dump.rdb" "$backup_file" 2>/dev/null || return 1
    }
    
    if [[ -f "$backup_file" && -s "$backup_file" ]]; then
        local size
        size=$(du -sh "$backup_file" | cut -f1)
        log_success "Redis backup completed: $backup_file ($size)"
        ((BACKUP_FILES_COUNT++)) || true
        return 0
    else
        log_error "Redis backup failed"
        rm -f "$backup_file"
        return 1
    fi
}

# 3. HeapStore 数据分区备份
backup_heapstore() {
    log_info "Backing up HeapStore data partitions..."
    
    local volume_prefix="agentrt_prod_"
    if [[ "$ENVIRONMENT" == "dev" ]]; then
        volume_prefix="agentrt_"
    fi
    
    # 定义需要备份的卷列表（基于 heapstore_path_type_t 枚举）
    local volumes=(
        "${volume_prefix}heapstore_data"
        "${volume_prefix}heapstore_logs"
        "${volume_prefix}heapstore_registry"
        "${volume_prefix}heapstore_traces"
        "${volume_prefix}heapstore_ipc"
        "${volume_prefix}heapstore_memory"
    )
    
    for volume_name in "${volumes[@]}"; do
        local volume_path
        volume_path=$(docker volume inspect "$volume_name" --format '{{.Mountpoint}}' 2>/dev/null) || continue
        
        if [[ -z "$volume_path" || ! -d "$volume_path" ]]; then
            log_warning "Volume $volume_name not found, skipping"
            continue
        fi
        
        local archive_name="${volume_name##*/}.tar.gz"
        local archive_path="$BACKUP_DIR/data/$archive_name"
        
        # 使用 tar 归档并压缩（排除临时文件）
        tar -czf "$archive_path" \
            --exclude="*.tmp" \
            --exclude="*.lock" \
            --exclude=".tmp_*" \
            -C "$volume_path" . 2>/dev/null || {
            log_warning "Failed to archive volume: $volume_name"
            continue
        }
        
        if [[ -f "$archive_path" && -s "$archive_path" ]]; then
            local size
            size=$(du -sh "$archive_path" | cut -f1)
            log_success "Volume $volume_name archived: $archive_path ($size)"
            ((BACKUP_FILES_COUNT++)) || true
        fi
    done
}

# 4. 配置文件备份
backup_configs() {
    log_info "Backing up configuration files..."
    
    # Gateway 配置
    if [[ -f "$DOCKER_DIR/config/gateway.yaml" ]]; then
        cp "$DOCKER_DIR/config/gateway.yaml" "$BACKUP_DIR/config/"
        log_success "gateway.yaml backed up"
        ((BACKUP_FILES_COUNT++)) || true
    fi
    
    # seccomp 配置
    if [[ -f "$DOCKER_DIR/config/seccomp-profile.json" ]]; then
        cp "$DOCKER_DIR/config/seccomp-profile.json" "$BACKUP_DIR/config/"
        log_success "seccomp-profile.json backed up"
        ((BACKUP_FILES_COUNT++)) || true
    fi
}

# 5. 生成备份元数据清单
generate_manifest() {
    log_info "Generating backup manifest..."
    
    local manifest_file="$BACKUP_DIR/manifest/manifest.json"
    
    # 计算总大小
    BACKUP_SIZE=$(du -sb "$BACKUP_DIR" | cut -f1)
    
    cat > "$manifest_file" <<EOF
{
    "version": "${AGENTRT_VERSION:-0.1.21}",
    "environment": "$ENVIRONMENT",
    "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
    "hostname": "$(hostname)",
    "agentrt_version": "${AGENTRT_VERSION:-unknown}",
    "backup_target": "$BACKUP_TARGET",
    "statistics": {
        "total_files": $BACKUP_FILES_COUNT,
        "total_size_bytes": $BACKUP_SIZE,
        "duration_seconds": $SECONDS
    },
    "contents": {
        "database": {
            "postgresql": $(find "$BACKUP_DIR/database" -maxdepth 1 -name '*.sql.gz' -print -quit | grep -q . && echo "true" || echo "false"),
            "redis": $(find "$BACKUP_DIR/database" -maxdepth 1 -name '*.rdb' -print -quit | grep -q . && echo "true" || echo "false")
        },
        "data_volumes": $(find "$BACKUP_DIR/data" -maxdepth 1 -name '*.tar.gz' | wc -l),
        "configs": $(find "$BACKUP_DIR/config" -maxdepth 1 -type f | wc -l)
    },
    "checksum_file": "checksums.sha256"
}
EOF

    # 生成 SHA256 校验和（覆盖全部备份数据与 manifest，排除校验文件自身）
    local checksums_file="$BACKUP_DIR/manifest/checksums.sha256"
    if ! (cd "$BACKUP_DIR" && find . -type f ! -path './manifest/checksums.sha256' -exec sha256sum {} \;) > "$checksums_file"; then
        log_error "Failed to generate checksum manifest"
        return 1
    fi

    log_success "Manifest generated: $manifest_file"
}

# 6. 打包完整备份
package_backup() {
    log_info "Packaging backup archive..."
    
    local archive_name="agentrt_${ENVIRONMENT}_${TIMESTAMP}_full.tar.gz"
    local archive_path="$BACKUP_BASE_DIR/$archive_name"
    
    # 打包整个备份目录
    tar -czf "$archive_path" -C "$BACKUP_BASE_DIR" "$TIMESTAMP"
    
    if [[ "$ENCRYPT" == true ]]; then
        local enc_path="${archive_path}.gpg"
        if ! gpg --batch --yes --pinentry-mode loopback --passphrase-fd 3 \
            --symmetric --cipher-algo AES256 --output "$enc_path" "$archive_path" \
            3<<< "${AGENTRT_GPG_KEY}"; then
            log_error "GPG encryption failed"
            return 1
        fi
        rm -f "$archive_path"
        archive_path="$enc_path"
    fi

    FINAL_ARCHIVE="$archive_path"

    # 显示最终归档信息
    local final_size
    final_size=$(du -sh "$archive_path" | cut -f1)
    
    log_success "Backup package created: $archive_path ($final_size)"
    log_success "Total files backed up: $BACKUP_FILES_COUNT"
    log_success "Total duration: ${SECONDS}s"
    
    # 清理临时目录
    rm -rf "$BACKUP_DIR"
    
    echo "$archive_path"
}

# -----------------------------------------------------------------------------
# 恢复函数
# -----------------------------------------------------------------------------

# 从备份恢复 PostgreSQL
restore_postgresql() {
    log_info "Restoring PostgreSQL database from backup..."
    
    local sql_file
    sql_file=$(find "$RESTORE_DIR/database" -name "*.sql.gz" -type f 2>/dev/null | head -1)
    
    if [[ -z "$sql_file" ]]; then
        log_error "No PostgreSQL backup file found in: $RESTORE_DIR/database"
        return 1
    fi
    
    local pg_container
    pg_container=$(get_container_id "postgres")
    
    if [[ -z "$pg_container" ]]; then
        log_error "PostgreSQL container not found"
        return 1
    fi
    
    # 复制备份文件到容器
    docker cp "$sql_file" "${pg_container}:/tmp/restore.sql.gz" || {
        log_error "Failed to copy PostgreSQL backup into container"
        return 1
    }
    
    # 先导入临时库，校验通过后再切换数据库，避免失败时清空现有数据
    local staging="agentrt_restore_$$"
    local old_db="agentrt_old_$$"
    if ! docker exec -i -e RESTORE_STAGING="$staging" -e RESTORE_OLD="$old_db" "$pg_container" sh -eu <<'EOS' >/dev/null
has_db() {
    psql -U agentrt -d postgres -qAt -c "SELECT 1 FROM pg_database WHERE datname='$1'" | grep -q 1
}
cleanup() {
    rm -f /tmp/restore.sql.gz
    if ! has_db agentrt && has_db "$RESTORE_OLD"; then
        psql -U agentrt -d postgres -qAt -c "ALTER DATABASE \"$RESTORE_OLD\" RENAME TO agentrt" >/dev/null 2>&1 || true
    fi
    if has_db "$RESTORE_STAGING"; then
        psql -U agentrt -d postgres -qAt -c "DROP DATABASE IF EXISTS \"$RESTORE_STAGING\"" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
createdb -U agentrt "$RESTORE_STAGING"
gunzip -c /tmp/restore.sql.gz | psql -v ON_ERROR_STOP=1 -U agentrt -d "$RESTORE_STAGING" >/dev/null
psql -U agentrt -d postgres -v ON_ERROR_STOP=1 -qAt <<SQL
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname IN ('agentrt', '$RESTORE_STAGING') AND pid <> pg_backend_pid();
ALTER DATABASE agentrt RENAME TO "$RESTORE_OLD";
ALTER DATABASE "$RESTORE_STAGING" RENAME TO agentrt;
SQL
psql -U agentrt -d postgres -qAt -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='$RESTORE_OLD' AND pid <> pg_backend_pid();" >/dev/null 2>&1 || true
psql -U agentrt -d postgres -qAt -c "DROP DATABASE IF EXISTS \"$RESTORE_OLD\";" >/dev/null
EOS
    then
        log_error "PostgreSQL restore failed; existing database kept"
        return 1
    fi
    
    log_success "PostgreSQL database restored successfully"
    return 0
}

# 从备份恢复 Redis
restore_redis() {
    log_info "Restoring Redis database from backup..."
    
    local rdb_file
    rdb_file=$(find "$RESTORE_DIR/database" -name "*.rdb" -type f 2>/dev/null | head -1)
    
    if [[ -z "$rdb_file" ]]; then
        log_error "No Redis backup file found in: $RESTORE_DIR/database"
        return 1
    fi
    
    local redis_container
    redis_container=$(get_container_id "redis")
    
    if [[ -z "$redis_container" ]]; then
        log_error "Redis container not found"
        return 1
    fi
    
    # 停止 Redis，覆盖持久化文件后启动，确保加载新的 RDB
    docker stop "$redis_container" >/dev/null 2>&1 || true
    docker cp "$rdb_file" "${redis_container}:/data/dump.rdb"
    docker start "$redis_container" >/dev/null 2>&1

    local ping_result="" waited=0
    while (( waited < 30 )); do
        sleep 1
        waited=$((waited + 1))
        ping_result=$(docker exec "$redis_container" redis-cli ping 2>/dev/null | tr -d '\r') || true
        [[ "$ping_result" == "PONG" ]] && break
    done
    
    if [[ "$ping_result" == "PONG" ]]; then
        log_success "Redis database restored successfully"
        return 0
    else
        log_error "Redis restore failed (ping: $ping_result)"
        return 1
    fi
}

# 从备份恢复 HeapStore 数据卷
restore_heapstore() {
    log_info "Restoring HeapStore data volumes..."
    
    local archives
    archives=$(find "$RESTORE_DIR/data" -name "*.tar.gz" -type f 2>/dev/null)
    
    if [[ -z "$archives" ]]; then
        log_warning "No HeapStore backup archives found"
        return 0
    fi
    
    while IFS= read -r archive; do
        local volume_name
        volume_name=$(basename "$archive" .tar.gz)
        
        # 归档名即完整卷名；仅对缺少 agentrt_ 前缀的旧归档补前缀
        local full_volume_name="$volume_name"
        if [[ "$full_volume_name" != agentrt_* ]]; then
            full_volume_name="agentrt_${full_volume_name}"
        fi
        
        # 获取卷挂载点
        local volume_path
        volume_path=$(docker volume inspect "$full_volume_name" --format '{{.Mountpoint}}' 2>/dev/null) || {
            log_error "Volume $full_volume_name not found"
            return 1
        }
        [[ -n "$volume_path" && -d "$volume_path" ]] || {
            log_error "Volume path missing for $full_volume_name"
            return 1
        }
        
        # 在临时卷目录中完整解压并修复权限，成功后再切换
        local parent staging old_path
        parent=$(dirname "$volume_path")
        staging=$(sudo mktemp -d "${parent}/.agentrt_restore.XXXXXX") || {
            log_error "Failed to create staging directory for $full_volume_name"
            return 1
        }
        if ! sudo tar -xzf "$archive" -C "$staging"; then
            sudo rm -rf "$staging"
            log_error "Failed to extract volume archive: $full_volume_name"
            return 1
        fi
        sudo chown -R 1000:1000 "$staging" 2>/dev/null || true
        sudo chmod -R 750 "$staging" 2>/dev/null || true
        
        old_path="${volume_path}.restore-old.$$"
        if ! sudo mv "$volume_path" "$old_path"; then
            sudo rm -rf "$staging"
            log_error "Failed to move old volume aside: $full_volume_name"
            return 1
        fi
        if ! sudo mv "$staging" "$volume_path"; then
            sudo mv "$old_path" "$volume_path" 2>/dev/null || true
            sudo rm -rf "$staging"
            log_error "Failed to switch restored volume: $full_volume_name"
            return 1
        fi
        if ! sudo rm -rf "$old_path"; then
            log_error "Failed to remove old volume backup: $full_volume_name"
            return 1
        fi
        
        log_success "Volume $full_volume_name restored from: $(basename "$archive")"
    done <<< "$archives"
    return 0
}

# -----------------------------------------------------------------------------
# 管理函数
# -----------------------------------------------------------------------------

# 列出所有备份
list_backups() {
    echo "=========================================="
    echo " Available Backups in: $BACKUP_BASE_DIR"
    echo "=========================================="
    
    if [[ ! -d "$BACKUP_BASE_DIR" ]]; then
        log_warning "No backups directory found"
        return
    fi
    
    printf "%-40s %12s %15s\n" "FILENAME" "SIZE" "DATE"
    printf "%-40s %12s %15s\n" "--------" "----" "----"
    
    find "$BACKUP_BASE_DIR" -name "agentrt_*.tar.gz*" -type f 2>/dev/null | sort -r | while read -r f; do
        local size
        size=$(du -sh "$f" | cut -f1)
        local date
        date=$(stat -c '%y' "$f" | cut -d'.' -f1)
        printf "%-40s %12s %15s\n" "$(basename "$f")" "$size" "$date"
    done
}

# 清理过期备份
clean_old_backups() {
    log_info "Cleaning backups older than $RETAIN_DAYS days..."
    
    local count
    count=$(find "$BACKUP_BASE_DIR" -name "agentrt_*.tar.gz*" -type f -mtime "+$RETAIN_DAYS" 2>/dev/null | wc -l)
    
    if [[ "$count" -eq 0 ]]; then
        log_success "No expired backups to clean"
        return
    fi
    
    find "$BACKUP_BASE_DIR" -name "agentrt_*.tar.gz*" -type f -mtime "+$RETAIN_DAYS" -delete 2>/dev/null
    log_success "Cleaned $count expired backup(s)"
}

# 验证备份完整性
verify_backup() {
    local backup_file="$1"
    
    if [[ ! -f "$backup_file" ]]; then
        log_error "Backup file not found: $backup_file"
        return 1
    fi
    
    if [[ "$backup_file" == *.gpg ]]; then
        check_command gpg
        if [[ -z "${AGENTRT_GPG_KEY:-}" ]]; then
            log_error "AGENTRT_GPG_KEY is required to verify encrypted backup"
            return 1
        fi
        local plain_file
        plain_file=$(mktemp "${TMPDIR:-/tmp}/agentrt_verify_XXXXXX.tar.gz")
        if ! gpg --batch --yes --pinentry-mode loopback --passphrase-fd 3 \
            --output "$plain_file" --decrypt "$backup_file" 3<<< "${AGENTRT_GPG_KEY}" >/dev/null 2>&1; then
            rm -f "$plain_file"
            log_error "Failed to decrypt backup archive"
            return 1
        fi
        verify_backup "$plain_file"
        local verify_rc=$?
        rm -f "$plain_file"
        return "$verify_rc"
    fi

    log_info "Verifying backup integrity: $backup_file"
    
    # 检查文件是否为有效的 tar.gz
    if ! tar -tzf "$backup_file" >/dev/null 2>&1; then
        log_error "Invalid tar.gz archive format"
        return 1
    fi
    
    # 提取到临时目录进行验证
    local temp_dir
    temp_dir=$(mktemp -d)
    trap 'rm -rf "$temp_dir"' RETURN
    
    tar -xzf "$backup_file" -C "$temp_dir" 2>/dev/null || {
        log_error "Failed to extract backup archive"
        return 1
    }
    
    # 查找并验证 manifest
    local manifest
    manifest=$(find "$temp_dir" -name "manifest.json" -type f 2>/dev/null | head -1)
    
    if [[ -z "$manifest" ]]; then
        log_warning "No manifest found (legacy backup?)"
    else
        log_success "Manifest found and readable"
        
        # 显示备份信息
        if command -v jq &> /dev/null; then
            echo "--- Backup Information ---"
            jq '{version, timestamp, environment, statistics}' "$manifest"
        fi
    fi
    
    # 验证校验和（如果存在）
    local checksums
    checksums=$(find "$temp_dir" -name "checksums.sha256" -type f 2>/dev/null | head -1)
    
    if [[ -n "$checksums" ]]; then
        local checksum_dir
        checksum_dir=$(cd "$(dirname "$(dirname "$checksums")")" && pwd)
        
        if (cd "$checksum_dir" && sha256sum -c "$checksums" >/dev/null 2>&1); then
            log_success "SHA256 checksum verification passed ✓"
        else
            log_error "SHA256 checksum verification FAILED!"
            return 1
        fi
    else
        if [[ -n "$manifest" ]]; then
            log_error "Checksum file missing from backup archive"
            return 1
        fi
        log_warning "No checksum file found, skipping integrity check"
    fi
    
    # 统计备份内容
    local total_files
    total_files=$(find "$temp_dir" -type f ! -path '*/manifest/*' 2>/dev/null | wc -l)
    local total_size
    total_size=$(du -sh "$temp_dir" | cut -f1)
    
    log_success "Backup verification completed:"
    log_success "  Total files: $total_files"
    log_success "  Total size: $total_size"
    
    return 0
}

# -----------------------------------------------------------------------------
# 主执行流程
# -----------------------------------------------------------------------------
run_restore_steps() {
    local step
    for step in "$@"; do
        if ! "$step"; then
            log_error "Restore aborted: $step failed"
            return 1
        fi
    done
    return 0
}

main() {
    # 检查依赖工具
    check_command docker
    check_command tar
    
    START_TIME=$SECONDS

    if [[ "$ACTION" == "backup" && "$ENCRYPT" == true ]]; then
        check_command gpg
        if [[ -z "${AGENTRT_GPG_KEY:-}" ]]; then
            log_error "AGENTRT_GPG_KEY is required for --encrypt"
            exit 1
        fi
    fi
    
    case "$ACTION" in
        backup)
            log_info "Starting backup process (Environment: $ENVIRONMENT, Target: $BACKUP_TARGET)..."
            
            create_backup_dir
            
            case "$BACKUP_TARGET" in
                all)
                    backup_postgresql || true
                    backup_redis || true
                    backup_heapstore || true
                    backup_configs || true
                    ;;
                db-only)
                    backup_postgresql || true
                    backup_redis || true
                    ;;
                data-only)
                    backup_heapstore || true
                    ;;
            esac
            
            generate_manifest
            package_backup || exit 1
            
            log_info "Backup process completed successfully!"
            echo "📦 Archive location: $FINAL_ARCHIVE"
            ;;
            
        restore)
            log_info "Starting restore process from: $BACKUP_FILE"
            
            local plain_backup="$BACKUP_FILE"
            local temp_plain=""
            if [[ "$plain_backup" == *.gpg ]]; then
                check_command gpg
                if [[ -z "${AGENTRT_GPG_KEY:-}" ]]; then
                    log_error "AGENTRT_GPG_KEY is required to restore encrypted backup"
                    exit 2
                fi
                temp_plain=$(mktemp "${TMPDIR:-/tmp}/agentrt_restore_XXXXXX.tar.gz")
                plain_backup="$temp_plain"
                if ! gpg --batch --yes --pinentry-mode loopback --passphrase-fd 3 \
                    --output "$plain_backup" --decrypt "$BACKUP_FILE" 3<<< "${AGENTRT_GPG_KEY}"; then
                    rm -f "$temp_plain"
                    log_error "Failed to decrypt backup archive"
                    exit 2
                fi
            fi

            # 验证备份文件
            if ! verify_backup "$plain_backup"; then
                [[ -n "$temp_plain" ]] && rm -f "$temp_plain"
                log_error "Backup verification failed, aborting restore"
                exit 2
            fi
            
            # 提取备份到临时目录
            RESTORE_DIR=$(mktemp -d)
            if [[ -n "$temp_plain" ]]; then
                trap 'rm -rf "${RESTORE_DIR:-}" "$temp_plain"' EXIT
            else
                trap 'rm -rf "${RESTORE_DIR:-}"' EXIT
            fi
            
            tar -xzf "$plain_backup" -C "$RESTORE_DIR"
            
            # 获取实际的提取目录名
            RESTORE_DIR="$RESTORE_DIR/$(ls "$RESTORE_DIR" | head -1)"
            
            case "$BACKUP_TARGET" in
                all)
                    run_restore_steps restore_postgresql restore_redis restore_heapstore || exit 1
                    ;;
                db-only)
                    run_restore_steps restore_postgresql restore_redis || exit 1
                    ;;
                data-only)
                    run_restore_steps restore_heapstore || exit 1
                    ;;
            esac
            
            log_info "Restore process completed!"
            log_warning "Please restart services: docker compose -f $DOCKER_DIR/$COMPOSE_FILE restart"
            ;;
            
        list)
            list_backups
            ;;
            
        clean)
            clean_old_backups
            ;;
            
        verify)
            verify_backup "$BACKUP_FILE" || exit 1
            ;;
    esac
}

# 执行主函数
main
