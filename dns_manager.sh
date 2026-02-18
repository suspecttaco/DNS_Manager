#!/bin/bash

#==============================================================================
# Script: DNS Server Manager - Fedora Server 43
# Descripcion: Instalacion, configuracion y administracion de BIND9
# Autor: Gomez Garcia Adiel
# Sistema: Fedora Server 43
#==============================================================================

set -euo pipefail

#==============================================================================
# CONSTANTES Y VARIABLES GLOBALES
#==============================================================================

readonly SCRIPT_VERSION="2.1.0"
readonly BIND_CONFIG="/etc/named.conf"
readonly BIND_ZONES_DIR="/var/named"
readonly BIND_DATA_DIR="/var/named/data"
readonly SYSTEMD_SERVICE="named"

# Variable global para override
OVERRIDE_MODE=false

# Blacklists
readonly BLACKLIST_DOMAINS=(
    "localhost"
    "local"
    "invalid"
    "test"
    "example.com"
    "example.net"
    "example.org"
    "example.edu"
)

readonly BLACKLIST_IPS=(
    "0.0.0.0"
    "255.255.255.255"
    "127.0.0.1"
    "127.0.0.53"
)

# Valores por defecto configurables
readonly DEFAULT_TTL=604800
readonly DEFAULT_REFRESH=604800
readonly DEFAULT_RETRY=86400
readonly DEFAULT_EXPIRE=2419200
readonly DEFAULT_NEGATIVE_CACHE=604800

# Colores para output
readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly NC='\033[0m'

#==============================================================================
# FUNCIONES DE UTILIDAD
#==============================================================================

log_error() {
    echo -e "${RED}[ERROR]${NC} $*" >&2
}

log_success() {
    echo -e "${GREEN}[OK]${NC} $*"
}

log_info() {
    echo -e "${YELLOW}[INFO]${NC} $*"
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        log_error "Este script requiere privilegios root"
        exit 1
    fi
}

check_dependency() {
    local cmd="$1"
    if ! command -v "$cmd" &>/dev/null; then
        return 1
    fi
    return 0
}

install_ipcalc() {
    if ! check_dependency ipcalc; then
        log_info "Instalando ipcalc..."
        dnf install -y ipcalc &>/dev/null || {
            log_error "No se pudo instalar ipcalc"
            exit 1
        }
    fi
}

is_blacklisted_domain() {
    local domain="$1"
    
    if [[ "$OVERRIDE_MODE" == true ]]; then
        return 1
    fi
    
    for blacklisted in "${BLACKLIST_DOMAINS[@]}"; do
        if [[ "$domain" == "$blacklisted" ]] || [[ "$domain" == *."$blacklisted" ]]; then
            return 0
        fi
    done
    
    return 1
}

is_blacklisted_ip() {
    local ip="$1"
    
    if [[ "$OVERRIDE_MODE" == true ]]; then
        return 1
    fi
    
    for blacklisted in "${BLACKLIST_IPS[@]}"; do
        if [[ "$ip" == "$blacklisted" ]]; then
            return 0
        fi
    done
    
    # Verificar rangos multicast (224.0.0.0/4)
    local first_octet
    first_octet=$(echo "$ip" | cut -d'.' -f1)
    if [[ "$first_octet" -ge 224 ]] && [[ "$first_octet" -le 239 ]]; then
        return 0
    fi
    
    # Verificar rango loopback (127.0.0.0/8)
    if [[ "$first_octet" == 127 ]]; then
        return 0
    fi
    
    return 1
}

validate_ip() {
    local ip="$1"
    
    if [[ "$OVERRIDE_MODE" == true ]]; then
        return 0
    fi
    
    install_ipcalc
    
    if ! ipcalc -c "$ip" &>/dev/null; then
        return 1
    fi
    
    if is_blacklisted_ip "$ip"; then
        return 1
    fi
    
    return 0
}

validate_ip_cidr() {
    local ip_cidr="$1"
    
    if [[ "$OVERRIDE_MODE" == true ]]; then
        return 0
    fi
    
    install_ipcalc
    
    if [[ ! "$ip_cidr" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
        return 1
    fi
    
    if ! ipcalc -c "$ip_cidr" &>/dev/null; then
        return 1
    fi
    
    local ip
    ip=$(extract_ip_from_cidr "$ip_cidr")
    
    if is_blacklisted_ip "$ip"; then
        return 1
    fi
    
    return 0
}

validate_ip_or_cidr() {
    local input="$1"
    
    if [[ "$OVERRIDE_MODE" == true ]]; then
        return 0
    fi
    
    if [[ "$input" =~ / ]]; then
        validate_ip_cidr "$input"
    else
        validate_ip "$input"
    fi
}

extract_ip_from_cidr() {
    local ip_cidr="$1"
    echo "$ip_cidr" | cut -d'/' -f1
}

extract_netmask_from_cidr() {
    local ip_cidr="$1"
    echo "$ip_cidr" | cut -d'/' -f2
}

validate_domain() {
    local domain="$1"
    
    if [[ "$OVERRIDE_MODE" == true ]]; then
        return 0
    fi
    
    local regex='^([a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$'
    
    if [[ ! $domain =~ $regex ]]; then
        return 1
    fi
    
    if is_blacklisted_domain "$domain"; then
        return 1
    fi
    
    return 0
}

validate_hostname() {
    local hostname="$1"
    
    if [[ "$OVERRIDE_MODE" == true ]]; then
        return 0
    fi
    
    local regex='^[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?$'
    
    if [[ $hostname =~ $regex ]]; then
        return 0
    fi
    return 1
}

get_reverse_zone_from_ip() {
    local ip="$1"
    local octets
    IFS='.' read -ra octets <<< "$ip"
    
    # Para clase C (mas comun)
    echo "${octets[2]}.${octets[1]}.${octets[0]}.in-addr.arpa"
}

get_reverse_ptr_name() {
    local ip="$1"
    local octets
    IFS='.' read -ra octets <<< "$ip"
    
    # Ultimo octeto para PTR
    echo "${octets[3]}"
}

#==============================================================================
# GESTION DE INTERFACES Y IP ESTATICA
#==============================================================================

list_network_interfaces() {
    echo "Interfaces de red disponibles:" >&2
    nmcli device status | awk 'NR>1 {printf "  %s - %s (%s)\n", $1, $2, $3}' >&2
}

get_interface_ip_cidr() {
    local interface="$1"
    ip addr show "$interface" 2>/dev/null | grep "inet " | awk '{print $2}' | head -n1
}

get_interface_ip() {
    local interface="$1"
    local ip_cidr
    ip_cidr=$(get_interface_ip_cidr "$interface")
    if [[ -n "$ip_cidr" ]]; then
        extract_ip_from_cidr "$ip_cidr"
    fi
}

get_interface_firewall_zone() {
    local interface="$1"
    
    if ! check_dependency firewall-cmd; then
        echo "public"
        return 0
    fi
    
    local zone
    zone=$(firewall-cmd --get-zone-of-interface="$interface" 2>/dev/null)
    
    if [[ -z "$zone" ]] || [[ "$zone" == "no zone" ]]; then
        zone=$(firewall-cmd --get-default-zone 2>/dev/null)
    fi
    
    if [[ -z "$zone" ]]; then
        zone="public"
    fi
    
    echo "$zone"
}

check_interface_exists() {
    local interface="$1"
    
    if [[ "$OVERRIDE_MODE" == true ]]; then
        return 0
    fi
    
    if ip link show "$interface" &>/dev/null; then
        return 0
    fi
    return 1
}

check_static_ip() {
    local interface="$1"
    
    if [[ -z "$interface" ]]; then
        return 1
    fi
    
    local connection
    connection=$(nmcli -t -f NAME,DEVICE connection show --active | grep ":${interface}$" | cut -d':' -f1)
    
    if [[ -z "$connection" ]]; then
        return 1
    fi
    
    if nmcli -f ipv4.method connection show "$connection" | grep -q "manual"; then
        return 0
    fi
    return 1
}

configure_static_ip() {
    local interface="$1"
    local ip_cidr="$2"
    local dns="$3"
    
    if ! check_interface_exists "$interface"; then
        log_error "La interfaz $interface no existe"
        return 1
    fi
    
    if ! validate_ip_cidr "$ip_cidr"; then
        log_error "IP/CIDR invalida: $ip_cidr"
        return 1
    fi
    
    if ! validate_ip "$dns"; then
        log_error "DNS invalida: $dns"
        return 1
    fi
    
    local connection
    connection=$(nmcli -t -f NAME,DEVICE connection show --active | grep ":${interface}$" | cut -d':' -f1)
    
    if [[ -z "$connection" ]]; then
        log_error "No se encontro conexion activa para $interface"
        return 1
    fi
    
    log_info "Configurando IP estatica en $interface..."
    
    nmcli connection modify "$connection" ipv4.addresses "$ip_cidr" || return 1
    nmcli connection modify "$connection" ipv4.dns "$dns" || return 1
    nmcli connection modify "$connection" ipv4.method manual || return 1
    nmcli connection up "$connection" || return 1
    
    log_success "IP estatica configurada: $ip_cidr"
    return 0
}

prompt_interface_selection() {
    list_network_interfaces
    
    local interface
    while true; do
        read -rp "Seleccione la interfaz para el servidor DNS: " interface >&2
        if check_interface_exists "$interface"; then
            echo "$interface"
            return 0
        fi
        log_error "Interfaz invalida: $interface"
    done
}

prompt_dns_ip_selection() {
    local interface="$1"
    local current_ip_cidr
    current_ip_cidr=$(get_interface_ip_cidr "$interface")
    
    if [[ -n "$current_ip_cidr" ]]; then
        echo "IP/CIDR actual de $interface: $current_ip_cidr" >&2
        read -rp "¿Desea usar esta IP para el servidor DNS? (s/n): " response >&2
        
        if [[ "$response" =~ ^[sS]$ ]]; then
            echo "$current_ip_cidr"
            return 0
        fi
    fi
    
    local new_ip
    while true; do
        read -rp "Ingrese la IP para el servidor DNS (con o sin CIDR, ej: 192.168.1.10/24): " new_ip >&2
        if validate_ip_or_cidr "$new_ip"; then
            echo "$new_ip"
            return 0
        fi
        log_error "IP invalida (formato: IP o IP/CIDR, ej: 192.168.1.10 o 192.168.1.10/24)"
    done
}

ensure_static_ip() {
    local interface="$1"
    local dns_ip_input="$2"
    
    local dns_ip
    local dns_ip_cidr
    
    if [[ "$dns_ip_input" =~ / ]]; then
        dns_ip=$(extract_ip_from_cidr "$dns_ip_input")
        dns_ip_cidr="$dns_ip_input"
    else
        dns_ip="$dns_ip_input"
        dns_ip_cidr=""
    fi
    
    local current_ip
    current_ip=$(get_interface_ip "$interface")
    local current_ip_cidr
    current_ip_cidr=$(get_interface_ip_cidr "$interface")
    
    if [[ "$dns_ip" != "$current_ip" ]]; then
        log_info "La IP del DNS ($dns_ip) es diferente a la IP actual ($current_ip)"
        
        if [[ -z "$dns_ip_cidr" ]]; then
            while true; do
                read -rp "Ingrese CIDR para $dns_ip (ej: 24 para /24): " cidr >&2
                if [[ "$cidr" =~ ^[0-9]+$ ]] && [ "$cidr" -ge 1 ] && [ "$cidr" -le 32 ]; then
                    dns_ip_cidr="$dns_ip/$cidr"
                    break
                fi
                log_error "CIDR invalido"
            done
        fi
        
        local dns
        while true; do
            read -rp "DNS primario: " dns >&2
            if validate_ip "$dns"; then
                break
            fi
            log_error "DNS invalida"
        done
        
        configure_static_ip "$interface" "$dns_ip_cidr" "$dns" || return 1
        return 0
    fi
    
    if check_static_ip "$interface"; then
        log_success "La interfaz $interface ya tiene IP estatica configurada"
        
        read -rp "¿Desea configurar/cambiar el DNS? (s/n): " response >&2
        
        if [[ "$response" =~ ^[sS]$ ]]; then
            local dns
            while true; do
                read -rp "DNS primario: " dns >&2
                if validate_ip "$dns"; then
                    break
                fi
                log_error "DNS invalida"
            done
            
            if [[ -z "$dns_ip_cidr" ]]; then
                dns_ip_cidr="$current_ip_cidr"
            fi
            
            configure_static_ip "$interface" "$dns_ip_cidr" "$dns" || return 1
        fi
        
        return 0
    fi
    
    log_info "La interfaz $interface no tiene IP estatica configurada"
    read -rp "¿Desea configurar IP estatica? (s/n): " response >&2
    
    if [[ ! "$response" =~ ^[sS]$ ]]; then
        log_info "Continuando sin configurar IP estatica"
        return 0
    fi
    
    local ip_cidr dns
    read -rp "IP/CIDR (actual: $current_ip_cidr, Enter para usar actual): " ip_cidr >&2
    if [[ -z "$ip_cidr" ]]; then
        ip_cidr="$current_ip_cidr"
    fi
    
    if ! validate_ip_cidr "$ip_cidr"; then
        log_error "IP/CIDR invalida"
        return 1
    fi
    
    while true; do
        read -rp "DNS primario: " dns >&2
        if validate_ip "$dns"; then
            break
        fi
        log_error "DNS invalida"
    done
    
    configure_static_ip "$interface" "$ip_cidr" "$dns"
}

#==============================================================================
# INSTALACION Y CONFIGURACION DE BIND9
#==============================================================================

check_bind_installed() {
    if rpm -q bind &>/dev/null; then
        return 0
    fi
    return 1
}

check_bind_running() {
    if systemctl is-active --quiet "$SYSTEMD_SERVICE"; then
        return 0
    fi
    return 1
}

install_bind() {
    if check_bind_installed; then
        log_info "BIND9 ya esta instalado"
        return 0
    fi
    
    log_info "Instalando BIND9..."
    
    dnf install -y bind bind-utils &>/dev/null || {
        log_error "Error al instalar BIND9"
        return 1
    }
    
    log_success "BIND9 instalado correctamente"
    return 0
}

fix_selinux_permissions() {
    log_info "Configurando permisos SELinux..."
    
    if ! check_dependency restorecon; then
        log_error "restorecon no esta disponible"
        return 1
    fi
    
    restorecon -rv /etc/named* &>/dev/null || true
    restorecon -rv /var/named &>/dev/null || true
    
    if check_dependency semanage; then
        semanage fcontext -a -t named_zone_t "/var/named/db\\..*" &>/dev/null || true
        semanage fcontext -a -t named_conf_t "/etc/named/zones\\.conf" &>/dev/null || true
        restorecon -v /var/named/db.* &>/dev/null || true
        restorecon -v /etc/named/zones.conf &>/dev/null || true
    fi
    
    log_success "Permisos SELinux configurados"
}

configure_firewall() {
    local interface="$1"
    
    if ! check_dependency firewall-cmd; then
        log_info "firewalld no esta disponible"
        return 0
    fi
    
    if ! systemctl is-active --quiet firewalld; then
        log_info "firewalld no esta activo"
        return 0
    fi
    
    log_info "Configurando firewall..."
    
    local zone
    zone=$(get_interface_firewall_zone "$interface")
    
    log_info "Zona de firewall detectada: $zone"
    
    firewall-cmd --zone="$zone" --permanent --add-service=dns &>/dev/null || true
    firewall-cmd --zone="$zone" --permanent --add-port=53/tcp &>/dev/null || true
    firewall-cmd --zone="$zone" --permanent --add-port=53/udp &>/dev/null || true
    firewall-cmd --reload &>/dev/null || true
    
    log_success "Firewall configurado en zona $zone"
}

configure_named_conf() {
    local listen_ip="$1"
    
    if [[ ! -f "${BIND_CONFIG}.bak" ]]; then
        cp "$BIND_CONFIG" "${BIND_CONFIG}.bak"
    fi
    
cat > "$BIND_CONFIG" <<'EOFCONFIG'
options {
    listen-on port 53 { 127.0.0.1; LISTEN_IP_PLACEHOLDER; };
    listen-on-v6 port 53 { ::1; };
    directory "/var/named";
    dump-file "/var/named/data/cache_dump.db";
    statistics-file "/var/named/data/named_stats.txt";
    memstatistics-file "/var/named/data/named_mem_stats.txt";
    secroots-file "/var/named/data/named.secroots";
    recursing-file "/var/named/data/named.recursing";
    allow-query { localhost; any; };
    
    recursion yes;
    
    dnssec-validation yes;
    
    managed-keys-directory "/var/named/dynamic";
    geoip-directory "/usr/share/GeoIP";
    
    pid-file "/run/named/named.pid";
    session-keyfile "/run/named/session.key";
    
    include "/etc/crypto-policies/back-ends/bind.config";
};

logging {
    channel default_debug {
        file "data/named.run";
        severity dynamic;
    };
};

zone "." IN {
    type hint;
    file "named.ca";
};

include "/etc/named.rfc1912.zones";
include "/etc/named.root.key";
include "/etc/named/zones.conf";
EOFCONFIG

    sed -i "s/LISTEN_IP_PLACEHOLDER/${listen_ip}/g" "$BIND_CONFIG"
    
    mkdir -p /etc/named
    touch /etc/named/zones.conf
    
    chown root:named "$BIND_CONFIG"
    chmod 640 "$BIND_CONFIG"
    chown root:named /etc/named/zones.conf
    chmod 640 /etc/named/zones.conf
    
    log_success "Archivo named.conf configurado con IP: $listen_ip"
}

start_bind_service() {
    local interface="$1"
    
    fix_selinux_permissions
    configure_firewall "$interface"
    
    systemctl enable "$SYSTEMD_SERVICE" &>/dev/null
    systemctl restart "$SYSTEMD_SERVICE" || {
        log_error "Error al iniciar BIND9"
        log_error "Ejecute: sudo journalctl -xeu named.service"
        return 1
    }
    
    log_success "Servicio BIND9 iniciado"
    return 0
}

#==============================================================================
# GESTION DE ZONAS DNS
#==============================================================================

get_zone_file_path() {
    local domain="$1"
    echo "${BIND_ZONES_DIR}/db.${domain}"
}

get_reverse_zone_file_path() {
    local reverse_zone="$1"
    echo "${BIND_ZONES_DIR}/db.${reverse_zone}"
}

zone_exists() {
    local domain="$1"
    
    if grep -q "zone \"${domain}\"" /etc/named/zones.conf 2>/dev/null; then
        return 0
    fi
    return 1
}

create_zone() {
    local domain="$1"
    local ip="$2"
    local ttl="${3:-$DEFAULT_TTL}"
    local refresh="${4:-$DEFAULT_REFRESH}"
    local retry="${5:-$DEFAULT_RETRY}"
    local expire="${6:-$DEFAULT_EXPIRE}"
    local negative="${7:-$DEFAULT_NEGATIVE_CACHE}"
    local serial
    serial=$(date +%Y%m%d%H)
    
    if ! validate_domain "$domain"; then
        log_error "Dominio invalido o en blacklist: $domain"
        return 1
    fi
    
    if ! validate_ip "$ip"; then
        log_error "IP invalida o en blacklist: $ip"
        return 1
    fi
    
    if zone_exists "$domain"; then
        log_error "La zona $domain ya existe"
        return 1
    fi
    
    local zone_file
    zone_file=$(get_zone_file_path "$domain")
    
    cat >> /etc/named/zones.conf <<EOF
zone "${domain}" {
    type master;
    file "${zone_file}";
    allow-update { none; };
};

EOF
    
    cat > "$zone_file" <<EOF
\$TTL    ${ttl}
@       IN      SOA     ns.${domain}. admin.${domain}. (
                        ${serial}       ; Serial
                        ${refresh}      ; Refresh
                        ${retry}        ; Retry
                        ${expire}       ; Expire
                        ${negative} )   ; Negative Cache TTL
;
@       IN      NS      ns.${domain}.
@       IN      A       ${ip}
ns      IN      A       ${ip}
www     IN      A       ${ip}
EOF
    
    chown root:named "$zone_file"
    chmod 640 "$zone_file"
    chown root:named /etc/named/zones.conf
    chmod 640 /etc/named/zones.conf
    
    if check_dependency restorecon; then
        restorecon -v "$zone_file" &>/dev/null || true
        restorecon -v /etc/named/zones.conf &>/dev/null || true
    fi
    
    if [[ "$OVERRIDE_MODE" != true ]]; then
        if ! named-checkconf; then
            log_error "Error en la configuracion de BIND"
            rm -f "$zone_file"
            sed -i "/zone \"${domain}\"/,/^$/d" /etc/named/zones.conf
            return 1
        fi
        
        if ! named-checkzone "$domain" "$zone_file" &>/dev/null; then
            log_error "Error en el archivo de zona"
            rm -f "$zone_file"
            sed -i "/zone \"${domain}\"/,/^$/d" /etc/named/zones.conf
            return 1
        fi
    fi
    
    systemctl reload "$SYSTEMD_SERVICE" || {
        log_error "Error al recargar BIND"
        return 1
    }
    
    log_success "Zona $domain creada correctamente"
    return 0
}

create_reverse_zone() {
    local ip="$1"
    local domain="$2"
    local ttl="${3:-$DEFAULT_TTL}"
    local refresh="${4:-$DEFAULT_REFRESH}"
    local retry="${5:-$DEFAULT_RETRY}"
    local expire="${6:-$DEFAULT_EXPIRE}"
    local negative="${7:-$DEFAULT_NEGATIVE_CACHE}"
    local serial
    serial=$(date +%Y%m%d%H)
    
    if ! validate_ip "$ip"; then
        log_error "IP invalida o en blacklist: $ip"
        return 1
    fi
    
    local reverse_zone
    reverse_zone=$(get_reverse_zone_from_ip "$ip")
    
    local ptr_name
    ptr_name=$(get_reverse_ptr_name "$ip")
    
    if zone_exists "$reverse_zone"; then
        log_info "La zona inversa $reverse_zone ya existe, añadiendo registro PTR"
        
        local zone_file
        zone_file=$(get_reverse_zone_file_path "$reverse_zone")
        
        # Verificar si el PTR ya existe
        if grep -q "^${ptr_name}[[:space:]]" "$zone_file"; then
            log_error "El registro PTR para $ip ya existe"
            return 1
        fi
        
        echo "${ptr_name}    IN      PTR     ${domain}." >> "$zone_file"
        
        # Actualizar serial
        sed -i "s/[0-9]\{10\}.*; Serial/${serial}       ; Serial/" "$zone_file"
        
        chown root:named "$zone_file"
        chmod 640 "$zone_file"
        
        if check_dependency restorecon; then
            restorecon -v "$zone_file" &>/dev/null || true
        fi
        
        if [[ "$OVERRIDE_MODE" != true ]]; then
            if ! named-checkzone "$reverse_zone" "$zone_file" &>/dev/null; then
                log_error "Error en el archivo de zona inversa"
                return 1
            fi
        fi
        
        systemctl reload "$SYSTEMD_SERVICE" || {
            log_error "Error al recargar BIND"
            return 1
        }
        
        log_success "Registro PTR añadido a zona inversa existente"
        return 0
    fi
    
    local zone_file
    zone_file=$(get_reverse_zone_file_path "$reverse_zone")
    
    cat >> /etc/named/zones.conf <<EOF
zone "${reverse_zone}" {
    type master;
    file "${zone_file}";
    allow-update { none; };
};

EOF
    
    cat > "$zone_file" <<EOF
\$TTL    ${ttl}
@       IN      SOA     ns.${domain}. admin.${domain}. (
                        ${serial}       ; Serial
                        ${refresh}      ; Refresh
                        ${retry}        ; Retry
                        ${expire}       ; Expire
                        ${negative} )   ; Negative Cache TTL
;
@       IN      NS      ns.${domain}.
${ptr_name}    IN      PTR     ${domain}.
EOF
    
    chown root:named "$zone_file"
    chmod 640 "$zone_file"
    chown root:named /etc/named/zones.conf
    chmod 640 /etc/named/zones.conf
    
    if check_dependency restorecon; then
        restorecon -v "$zone_file" &>/dev/null || true
        restorecon -v /etc/named/zones.conf &>/dev/null || true
    fi
    
    if [[ "$OVERRIDE_MODE" != true ]]; then
        if ! named-checkconf; then
            log_error "Error en la configuracion de BIND"
            rm -f "$zone_file"
            sed -i "/zone \"${reverse_zone}\"/,/^$/d" /etc/named/zones.conf
            return 1
        fi
        
        if ! named-checkzone "$reverse_zone" "$zone_file" &>/dev/null; then
            log_error "Error en el archivo de zona inversa"
            rm -f "$zone_file"
            sed -i "/zone \"${reverse_zone}\"/,/^$/d" /etc/named/zones.conf
            return 1
        fi
    fi
    
    systemctl reload "$SYSTEMD_SERVICE" || {
        log_error "Error al recargar BIND"
        return 1
    }
    
    log_success "Zona inversa $reverse_zone creada correctamente"
    return 0
}

list_zones() {
    if [[ ! -f /etc/named/zones.conf ]]; then
        log_info "No hay zonas configuradas"
        return 0
    fi
    
    log_info "Zonas DNS configuradas:"
    grep "^zone" /etc/named/zones.conf | awk '{print $2}' | tr -d '"' | while read -r zone; do
        echo "  - $zone"
    done
}

delete_zone() {
    local domain="$1"
    
    if ! validate_domain "$domain"; then
        log_error "Dominio invalido: $domain"
        return 1
    fi
    
    if ! zone_exists "$domain"; then
        log_error "La zona $domain no existe"
        return 1
    fi
    
    local zone_file
    zone_file=$(get_zone_file_path "$domain")
    
    sed -i "/zone \"${domain}\"/,/^$/d" /etc/named/zones.conf
    rm -f "$zone_file"
    
    systemctl reload "$SYSTEMD_SERVICE" || {
        log_error "Error al recargar BIND"
        return 1
    }
    
    log_success "Zona $domain eliminada"
    return 0
}

add_record() {
    local domain="$1"
    local hostname="$2"
    local type="$3"
    local value="$4"
    
    if ! validate_domain "$domain"; then
        log_error "Dominio invalido: $domain"
        return 1
    fi
    
    if ! validate_hostname "$hostname"; then
        log_error "Hostname invalido: $hostname"
        return 1
    fi
    
    if ! zone_exists "$domain"; then
        log_error "La zona $domain no existe"
        return 1
    fi
    
    local zone_file
    zone_file=$(get_zone_file_path "$domain")
    
    case "$type" in
        A)
            if ! validate_ip "$value"; then
                log_error "IP invalida: $value"
                return 1
            fi
            echo "${hostname}      IN      A       ${value}" >> "$zone_file"
            ;;
        CNAME)
            if [[ "$OVERRIDE_MODE" != true ]]; then
                if ! validate_domain "$value" && ! validate_hostname "$value"; then
                    log_error "Valor CNAME invalido: $value"
                    return 1
                fi
            fi
            echo "${hostname}      IN      CNAME   ${value}." >> "$zone_file"
            ;;
        *)
            log_error "Tipo de registro no soportado: $type"
            return 1
            ;;
    esac
    
    local serial
    serial=$(date +%Y%m%d%H)
    sed -i "s/[0-9]\{10\}.*; Serial/${serial}       ; Serial/" "$zone_file"
    
    chown root:named "$zone_file"
    chmod 640 "$zone_file"
    
    if check_dependency restorecon; then
        restorecon -v "$zone_file" &>/dev/null || true
    fi
    
    if [[ "$OVERRIDE_MODE" != true ]]; then
        if ! named-checkzone "$domain" "$zone_file" &>/dev/null; then
            log_error "Error en el archivo de zona"
            return 1
        fi
    fi
    
    systemctl reload "$SYSTEMD_SERVICE" || {
        log_error "Error al recargar BIND"
        return 1
    }
    
    log_success "Registro $hostname ($type) añadido a $domain"
    return 0
}

show_zone() {
    local domain="$1"
    
    if ! validate_domain "$domain"; then
        log_error "Dominio invalido: $domain"
        return 1
    fi
    
    if ! zone_exists "$domain"; then
        log_error "La zona $domain no existe"
        return 1
    fi
    
    local zone_file
    zone_file=$(get_zone_file_path "$domain")
    
    log_info "Contenido de la zona $domain:"
    cat "$zone_file"
}

#==============================================================================
# GESTION DE LOGS
#==============================================================================

show_logs() {
    local lines="${1:-50}"
    
    log_info "Mostrando ultimas $lines lineas de logs del servicio named:"
    journalctl -u named.service -n "$lines" --no-pager
}

show_logs_follow() {
    log_info "Mostrando logs en tiempo real (Ctrl+C para salir):"
    journalctl -u named.service -f
}

show_logs_errors() {
    log_info "Mostrando solo errores del servicio named:"
    journalctl -u named.service -p err --no-pager
}

#==============================================================================
# VALIDACION Y PRUEBAS
#==============================================================================

test_resolution() {
    local domain="$1"
    
    if ! validate_domain "$domain"; then
        log_error "Dominio invalido: $domain"
        return 1
    fi
    
    log_info "Probando resolucion de $domain..."
    
    if ! check_dependency dig; then
        log_error "dig no esta disponible"
        return 1
    fi
    
    local result
    result=$(dig @127.0.0.1 "$domain" +short)
    
    if [[ -n "$result" ]]; then
        log_success "Resolucion exitosa: $domain -> $result"
        return 0
    else
        log_error "No se pudo resolver $domain"
        return 1
    fi
}

test_www_resolution() {
    local domain="$1"
    
    if ! validate_domain "$domain"; then
        log_error "Dominio invalido: $domain"
        return 1
    fi
    
    log_info "Probando resolucion de www.$domain..."
    
    local result
    result=$(dig @127.0.0.1 "www.$domain" +short)
    
    if [[ -n "$result" ]]; then
        log_success "Resolucion exitosa: www.$domain -> $result"
        return 0
    else
        log_error "No se pudo resolver www.$domain"
        return 1
    fi
}

test_reverse_resolution() {
    local ip="$1"
    
    if ! validate_ip "$ip"; then
        log_error "IP invalida: $ip"
        return 1
    fi
    
    log_info "Probando resolucion inversa de $ip..."
    
    if ! check_dependency dig; then
        log_error "dig no esta disponible"
        return 1
    fi
    
    local result
    result=$(dig @127.0.0.1 -x "$ip" +short)
    
    if [[ -n "$result" ]]; then
        log_success "Resolucion inversa exitosa: $ip -> $result"
        return 0
    else
        log_error "No se pudo resolver inversamente $ip"
        return 1
    fi
}

validate_bind_config() {
    log_info "Validando configuracion de BIND..."
    
    if named-checkconf; then
        log_success "Configuracion valida"
        return 0
    else
        log_error "Configuracion invalida"
        return 1
    fi
}

check_bind_status() {
    if check_bind_running; then
        log_success "BIND9 esta en ejecucion"
        systemctl status "$SYSTEMD_SERVICE" --no-pager
        return 0
    else
        log_error "BIND9 no esta en ejecucion"
        return 1
    fi
}

#==============================================================================
# FUNCION DE AYUDA
#==============================================================================

show_help() {
    cat <<EOF
DNS Server Manager v${SCRIPT_VERSION} - Fedora Server 43

USO: $0 [COMANDO] [-o|--override] [OPCIONES]

INSTALACION:
  install --interface IFACE [--ip IP[/CIDR]]    Instala y configura BIND9

IP ESTATICA:
  list-interfaces                               Lista interfaces de red
  check-static-ip --interface IFACE             Verifica IP estatica
  set-static-ip --interface IFACE --ip IP/CIDR --dns DNS
                                                Configura IP estatica

ZONAS:
  create-zone --domain DOMINIO --ip IP [--ttl TTL] [--refresh R] [--retry RT] [--expire E] [--negative N]
                                                Crea zona DNS (con SOA personalizado)
  create-reverse-zone --ip IP --domain DOMINIO [opciones SOA]
                                                Crea zona inversa (PTR)
  list-zones                                    Lista zonas
  show-zone --domain DOMINIO                    Muestra contenido de zona
  delete-zone --domain DOMINIO                  Elimina zona

REGISTROS:
  add-record --domain DOMINIO --hostname HOST --type A|CNAME --value VALOR
                                                Añade registro a zona

LOGS:
  logs [--lines N]                              Muestra logs (default: 50)
  logs-follow                                   Logs en tiempo real
  logs-errors                                   Solo errores

VALIDACION:
  validate                                      Valida configuracion BIND
  test --domain DOMINIO                         Prueba resolucion DNS
  test-reverse --ip IP                          Prueba resolucion inversa
  status                                        Estado del servicio

  -h, --help                                    Muestra esta ayuda

OVERRIDE:
  -o, --override                                Omite validaciones y blacklist

VALORES SOA POR DEFECTO:
  TTL: ${DEFAULT_TTL}s (7 dias)
  Refresh: ${DEFAULT_REFRESH}s (7 dias)
  Retry: ${DEFAULT_RETRY}s (1 dia)
  Expire: ${DEFAULT_EXPIRE}s (28 dias)
  Negative: ${DEFAULT_NEGATIVE_CACHE}s (7 dias)

EOF
}

#==============================================================================
# FUNCION PRINCIPAL
#==============================================================================

main() {
    if [[ $# -eq 0 ]]; then
        show_help
        exit 0
    fi
    
    check_root
    
    local command="$1"
    shift
    
    if [[ "$command" == "-o" ]] || [[ "$command" == "--override" ]]; then
        OVERRIDE_MODE=true
        if [[ $# -eq 0 ]]; then
            show_help
            exit 0
        fi
        command="$1"
        shift
    fi
    
    case "$command" in
        -h|--help)
            show_help
            ;;
            
        install)
            local interface="" ip=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --interface)
                        interface="$2"
                        shift 2
                        ;;
                    --ip)
                        ip="$2"
                        shift 2
                        ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$interface" ]]; then
                interface=$(prompt_interface_selection)
            fi
            
            if ! check_interface_exists "$interface"; then
                log_error "La interfaz $interface no existe"
                exit 1
            fi
            
            if [[ -z "$ip" ]]; then
                ip=$(prompt_dns_ip_selection "$interface")
            fi
            
            if ! validate_ip_or_cidr "$ip"; then
                log_error "IP invalida: $ip"
                exit 1
            fi
            
            local bind_ip
            if [[ "$ip" =~ / ]]; then
                bind_ip=$(extract_ip_from_cidr "$ip")
            else
                bind_ip="$ip"
            fi
            
            ensure_static_ip "$interface" "$ip"
            
            install_bind || exit 1
            configure_named_conf "$bind_ip" || exit 1
            start_bind_service "$interface" || exit 1
            ;;
            
        list-interfaces)
            list_network_interfaces
            ;;
            
        check-static-ip)
            local interface=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --interface) interface="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$interface" ]]; then
                log_error "Se requiere --interface"
                exit 1
            fi
            
            if check_static_ip "$interface"; then
                log_success "IP estatica configurada en $interface"
                exit 0
            else
                log_info "No hay IP estatica configurada en $interface"
                exit 1
            fi
            ;;
            
        set-static-ip)
            local interface="" ip="" dns=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --interface) interface="$2"; shift 2 ;;
                    --ip) ip="$2"; shift 2 ;;
                    --dns) dns="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$interface" ]] || [[ -z "$ip" ]] || [[ -z "$dns" ]]; then
                log_error "Se requieren --interface, --ip y --dns"
                exit 1
            fi
            
            if ! validate_ip_cidr "$ip"; then
                log_error "IP debe incluir CIDR (ej: 192.168.1.10/24)"
                exit 1
            fi
            
            configure_static_ip "$interface" "$ip" "$dns" || exit 1
            ;;
            
        create-zone)
            local domain="" ip="" ttl="" refresh="" retry="" expire="" negative=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain) domain="$2"; shift 2 ;;
                    --ip) ip="$2"; shift 2 ;;
                    --ttl) ttl="$2"; shift 2 ;;
                    --refresh) refresh="$2"; shift 2 ;;
                    --retry) retry="$2"; shift 2 ;;
                    --expire) expire="$2"; shift 2 ;;
                    --negative) negative="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$domain" ]] || [[ -z "$ip" ]]; then
                log_error "Se requieren --domain y --ip"
                exit 1
            fi
            
            create_zone "$domain" "$ip" "$ttl" "$refresh" "$retry" "$expire" "$negative" || exit 1
            ;;
            
        create-reverse-zone)
            local ip="" domain="" ttl="" refresh="" retry="" expire="" negative=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --ip) ip="$2"; shift 2 ;;
                    --domain) domain="$2"; shift 2 ;;
                    --ttl) ttl="$2"; shift 2 ;;
                    --refresh) refresh="$2"; shift 2 ;;
                    --retry) retry="$2"; shift 2 ;;
                    --expire) expire="$2"; shift 2 ;;
                    --negative) negative="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$ip" ]] || [[ -z "$domain" ]]; then
                log_error "Se requieren --ip y --domain"
                exit 1
            fi
            
            create_reverse_zone "$ip" "$domain" "$ttl" "$refresh" "$retry" "$expire" "$negative" || exit 1
            ;;
            
        list-zones)
            list_zones
            ;;
            
        show-zone)
            local domain=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain) domain="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$domain" ]]; then
                log_error "Se requiere --domain"
                exit 1
            fi
            
            show_zone "$domain" || exit 1
            ;;
            
        delete-zone)
            local domain=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain) domain="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$domain" ]]; then
                log_error "Se requiere --domain"
                exit 1
            fi
            
            delete_zone "$domain" || exit 1
            ;;
            
        add-record)
            local domain="" hostname="" type="" value=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain) domain="$2"; shift 2 ;;
                    --hostname) hostname="$2"; shift 2 ;;
                    --type) type="$2"; shift 2 ;;
                    --value) value="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$domain" ]] || [[ -z "$hostname" ]] || [[ -z "$type" ]] || [[ -z "$value" ]]; then
                log_error "Se requieren --domain, --hostname, --type y --value"
                exit 1
            fi
            
            add_record "$domain" "$hostname" "$type" "$value" || exit 1
            ;;
            
        logs)
            local lines="50"
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --lines) lines="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            show_logs "$lines"
            ;;
            
        logs-follow)
            show_logs_follow
            ;;
            
        logs-errors)
            show_logs_errors
            ;;
            
        validate)
            validate_bind_config || exit 1
            ;;
            
        test)
            local domain=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain) domain="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$domain" ]]; then
                log_error "Se requiere --domain"
                exit 1
            fi
            
            test_resolution "$domain" || exit 1
            test_www_resolution "$domain" || exit 1
            ;;
            
        test-reverse)
            local ip=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --ip) ip="$2"; shift 2 ;;
                    *)
                        log_error "Opcion desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$ip" ]]; then
                log_error "Se requiere --ip"
                exit 1
            fi
            
            test_reverse_resolution "$ip" || exit 1
            ;;
            
        status)
            check_bind_status
            ;;
            
        *)
            log_error "Comando desconocido: $command"
            show_help
            exit 1
            ;;
    esac
}

#==============================================================================
# PUNTO DE ENTRADA
#==============================================================================

main "$@"