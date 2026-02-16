#!/bin/bash

#==============================================================================
# Script: DNS Server Manager - Fedora Server 43
# Descripción: Instalación, configuración y administración de BIND9
# Autor: Automatización DNS
# Sistema: Fedora Server 43
#==============================================================================

set -euo pipefail

#==============================================================================
# CONSTANTES Y VARIABLES GLOBALES
#==============================================================================

readonly SCRIPT_VERSION="1.0.0"
readonly BIND_CONFIG="/etc/named.conf"
readonly BIND_ZONES_DIR="/var/named"
readonly BIND_DATA_DIR="/var/named/data"
readonly SYSTEMD_SERVICE="named"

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

validate_ip() {
    local ip="$1"
    install_ipcalc
    
    if ipcalc -c "$ip" &>/dev/null; then
        return 0
    fi
    return 1
}

validate_domain() {
    local domain="$1"
    local regex='^([a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$'
    
    if [[ $domain =~ $regex ]]; then
        return 0
    fi
    return 1
}

validate_hostname() {
    local hostname="$1"
    local regex='^[a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?$'
    
    if [[ $hostname =~ $regex ]]; then
        return 0
    fi
    return 1
}

#==============================================================================
# GESTIÓN DE INTERFACES Y IP ESTÁTICA
#==============================================================================

list_network_interfaces() {
    echo "Interfaces de red disponibles:" >&2
    nmcli device status | awk 'NR>1 {printf "  %s - %s (%s)\n", $1, $2, $3}' >&2
}

get_interface_ip() {
    local interface="$1"
    ip addr show "$interface" 2>/dev/null | grep "inet " | awk '{print $2}' | cut -d'/' -f1 | head -n1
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
    local ip="$2"
    local netmask="$3"
    local dns="$4"
    
    if ! check_interface_exists "$interface"; then
        log_error "La interfaz $interface no existe"
        return 1
    fi
    
    if ! validate_ip "$ip"; then
        log_error "IP inválida: $ip"
        return 1
    fi
    
    if ! validate_ip "$dns"; then
        log_error "DNS inválida: $dns"
        return 1
    fi
    
    local connection
    connection=$(nmcli -t -f NAME,DEVICE connection show --active | grep ":${interface}$" | cut -d':' -f1)
    
    if [[ -z "$connection" ]]; then
        log_error "No se encontró conexión activa para $interface"
        return 1
    fi
    
    log_info "Configurando IP estática en $interface..."
    
    nmcli connection modify "$connection" ipv4.addresses "$ip/$netmask" || return 1
    nmcli connection modify "$connection" ipv4.dns "$dns" || return 1
    nmcli connection modify "$connection" ipv4.method manual || return 1
    nmcli connection up "$connection" || return 1
    
    log_success "IP estática configurada correctamente"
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
        log_error "Interfaz inválida: $interface"
    done
}

prompt_use_current_ip() {
    local interface="$1"
    local current_ip
    current_ip=$(get_interface_ip "$interface")
    
    if [[ -z "$current_ip" ]]; then
        return 1
    fi
    
    echo "IP actual de $interface: $current_ip" >&2
    read -rp "¿Desea usar esta IP para el servidor DNS? (s/n): " response >&2
    
    if [[ "$response" =~ ^[sS]$ ]]; then
        echo "$current_ip"
        return 0
    fi
    return 1
}

prompt_static_ip_config() {
    local interface="$1"
    
    if check_static_ip "$interface"; then
        log_success "La interfaz $interface ya tiene IP estática configurada"
        return 0
    fi
    
    log_info "La interfaz $interface no tiene IP estática configurada"
    
    read -rp "¿Desea configurar una IP estática? (s/n): " response >&2
    
    if [[ ! "$response" =~ ^[sS]$ ]]; then
        log_info "Continuando sin configurar IP estática"
        return 0
    fi
    
    local ip netmask dns
    
    while true; do
        read -rp "IP del servidor: " ip >&2
        if validate_ip "$ip"; then
            break
        fi
        log_error "IP inválida"
    done
    
    while true; do
        read -rp "Máscara de red (ej: 24): " netmask >&2
        if [[ "$netmask" =~ ^[0-9]+$ ]] && [ "$netmask" -ge 1 ] && [ "$netmask" -le 32 ]; then
            break
        fi
        log_error "Máscara inválida"
    done
    
    while true; do
        read -rp "DNS primario: " dns >&2
        if validate_ip "$dns"; then
            break
        fi
        log_error "DNS inválida"
    done
    
    configure_static_ip "$interface" "$ip" "$netmask" "$dns"
}

#==============================================================================
# INSTALACIÓN Y CONFIGURACIÓN DE BIND9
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
        log_info "BIND9 ya está instalado"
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
        log_error "restorecon no está disponible"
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
        log_info "firewalld no está disponible"
        return 0
    fi
    
    if ! systemctl is-active --quiet firewalld; then
        log_info "firewalld no está activo"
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
    
    log_success "Archivo named.conf configurado"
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
# GESTIÓN DE ZONAS DNS
#==============================================================================

get_zone_file_path() {
    local domain="$1"
    echo "${BIND_ZONES_DIR}/db.${domain}"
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
    local serial
    serial=$(date +%Y%m%d%H)
    
    if ! validate_domain "$domain"; then
        log_error "Dominio inválido: $domain"
        return 1
    fi
    
    if ! validate_ip "$ip"; then
        log_error "IP inválida: $ip"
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
\$TTL    604800
@       IN      SOA     ns.${domain}. admin.${domain}. (
                        ${serial}       ; Serial
                        604800          ; Refresh
                        86400           ; Retry
                        2419200         ; Expire
                        604800 )        ; Negative Cache TTL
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
    
    if ! named-checkconf; then
        log_error "Error en la configuración de BIND"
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
    
    systemctl reload "$SYSTEMD_SERVICE" || {
        log_error "Error al recargar BIND"
        return 1
    }
    
    log_success "Zona $domain creada correctamente"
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
        log_error "Dominio inválido: $domain"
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
        log_error "Dominio inválido: $domain"
        return 1
    fi
    
    if ! validate_hostname "$hostname"; then
        log_error "Hostname inválido: $hostname"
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
                log_error "IP inválida: $value"
                return 1
            fi
            echo "${hostname}      IN      A       ${value}" >> "$zone_file"
            ;;
        CNAME)
            if ! validate_domain "$value" && ! validate_hostname "$value"; then
                log_error "Valor CNAME inválido: $value"
                return 1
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
    
    if ! named-checkzone "$domain" "$zone_file" &>/dev/null; then
        log_error "Error en el archivo de zona"
        return 1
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
        log_error "Dominio inválido: $domain"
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
# GESTIÓN DE LOGS
#==============================================================================

show_logs() {
    local lines="${1:-50}"
    
    log_info "Mostrando últimas $lines líneas de logs del servicio named:"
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
# VALIDACIÓN Y PRUEBAS
#==============================================================================

test_resolution() {
    local domain="$1"
    
    if ! validate_domain "$domain"; then
        log_error "Dominio inválido: $domain"
        return 1
    fi
    
    log_info "Probando resolución de $domain..."
    
    if ! check_dependency dig; then
        log_error "dig no está disponible"
        return 1
    fi
    
    local result
    result=$(dig @127.0.0.1 "$domain" +short)
    
    if [[ -n "$result" ]]; then
        log_success "Resolución exitosa: $domain -> $result"
        return 0
    else
        log_error "No se pudo resolver $domain"
        return 1
    fi
}

test_www_resolution() {
    local domain="$1"
    
    if ! validate_domain "$domain"; then
        log_error "Dominio inválido: $domain"
        return 1
    fi
    
    log_info "Probando resolución de www.$domain..."
    
    local result
    result=$(dig @127.0.0.1 "www.$domain" +short)
    
    if [[ -n "$result" ]]; then
        log_success "Resolución exitosa: www.$domain -> $result"
        return 0
    else
        log_error "No se pudo resolver www.$domain"
        return 1
    fi
}

validate_bind_config() {
    log_info "Validando configuración de BIND..."
    
    if named-checkconf; then
        log_success "Configuración válida"
        return 0
    else
        log_error "Configuración inválida"
        return 1
    fi
}

check_bind_status() {
    if check_bind_running; then
        log_success "BIND9 está en ejecución"
        systemctl status "$SYSTEMD_SERVICE" --no-pager
        return 0
    else
        log_error "BIND9 no está en ejecución"
        return 1
    fi
}

#==============================================================================
# FUNCIÓN DE AYUDA
#==============================================================================

show_help() {
    cat <<EOF
DNS Server Manager v${SCRIPT_VERSION} - Fedora Server 43

USO: $0 [COMANDO] [OPCIONES]

  install --interface IFACE [--ip IP] -> Instala y configura BIND9
      --interface: Interfaz de red a utilizar (requerido)
      --ip: IP del servidor DNS (opcional, pregunta si usar IP actual)

  list-interfaces -> Lista todas las interfaces de red disponibles
  
  check-static-ip --interface IFACE -> Verifica si la interfaz tiene IP estática
      --interface: Interfaz a verificar (requerido)
  
  set-static-ip --interface IFACE --ip IP --netmask MASK --dns DNS -> Configura IP estática en la interfaz
      --interface: Interfaz de red (requerido)
      --ip: Dirección IP (requerido)
      --netmask: Máscara en formato CIDR (requerido)
      --dns: Servidor DNS primario (requerido)

  create-zone --domain DOMINIO --ip IP -> Crea una nueva zona DNS
      --domain: Nombre del dominio (requerido)
      --ip: Dirección IP para el dominio (requerido)
  
  list-zones -> Lista todas las zonas DNS configuradas
  
  show-zone --domain DOMINIO -> Muestra el contenido de una zona específica
      --domain: Nombre del dominio (requerido)
  
  delete-zone --domain DOMINIO -> Elimina una zona DNS
      --domain: Nombre del dominio (requerido)

  add-record --domain DOMINIO --hostname HOST --type TIPO --value VALOR -> Añade un nuevo registro a una zona existente
      --domain: Dominio de la zona (requerido)
      --hostname: Nombre del host (requerido)
      --type: Tipo de registro (A o CNAME) (requerido)
      --value: Valor del registro (requerido)

  logs [--lines N] -> Muestra los logs del servicio BIND9
      --lines: Número de líneas a mostrar (default: 50)
  
  logs-follow -> Muestra logs en tiempo real
  
  logs-errors -> Muestra solo mensajes de error

  validate    -> Valida la configuración de BIND9
  
  test --domain DOMINIO -> Prueba la resolución de un dominio y su subdominio www
      --domain: Dominio a probar (requerido)
  
  status -> Muestra el estado del servicio BIND9

  -h, --help -> Muestra esta ayuda
EOF
}

#==============================================================================
# FUNCIÓN PRINCIPAL
#==============================================================================

main() {
    if [[ $# -eq 0 ]]; then
        show_help
        exit 0
    fi
    
    check_root
    
    local command="$1"
    shift
    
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
                        log_error "Opción desconocida: $1"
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
                if ! ip=$(prompt_use_current_ip "$interface"); then
                    while true; do
                        read -rp "Ingrese la IP para el servidor DNS: " ip >&2
                        if validate_ip "$ip"; then
                            break
                        fi
                        log_error "IP inválida"
                    done
                fi
            fi
            
            prompt_static_ip_config "$interface"
            
            install_bind || exit 1
            configure_named_conf "$ip" || exit 1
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
                        log_error "Opción desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$interface" ]]; then
                log_error "Se requiere --interface"
                exit 1
            fi
            
            if check_static_ip "$interface"; then
                log_success "IP estática configurada en $interface"
                exit 0
            else
                log_info "No hay IP estática configurada en $interface"
                exit 1
            fi
            ;;
            
        set-static-ip)
            local interface="" ip="" netmask="" dns=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --interface) interface="$2"; shift 2 ;;
                    --ip) ip="$2"; shift 2 ;;
                    --netmask) netmask="$2"; shift 2 ;;
                    --dns) dns="$2"; shift 2 ;;
                    *)
                        log_error "Opción desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$interface" ]] || [[ -z "$ip" ]] || [[ -z "$netmask" ]] || [[ -z "$dns" ]]; then
                log_error "Se requieren --interface, --ip, --netmask y --dns"
                exit 1
            fi
            
            configure_static_ip "$interface" "$ip" "$netmask" "$dns" || exit 1
            ;;
            
        create-zone)
            local domain="" ip=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --domain) domain="$2"; shift 2 ;;
                    --ip) ip="$2"; shift 2 ;;
                    *)
                        log_error "Opción desconocida: $1"
                        exit 1
                        ;;
                esac
            done
            
            if [[ -z "$domain" ]] || [[ -z "$ip" ]]; then
                log_error "Se requieren --domain y --ip"
                exit 1
            fi
            
            create_zone "$domain" "$ip" || exit 1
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
                        log_error "Opción desconocida: $1"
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
                        log_error "Opción desconocida: $1"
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
                        log_error "Opción desconocida: $1"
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
                        log_error "Opción desconocida: $1"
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
                        log_error "Opción desconocida: $1"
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