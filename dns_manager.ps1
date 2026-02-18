#Requires -Version 5.1
#Requires -RunAsAdministrator

<#
.SYNOPSIS
    DNS Server Manager - Windows Server 2022
.DESCRIPTION
    Instalación, configuración y administración de DNS Server en Windows
.NOTES
    Version: 1.0.0
    Sistema: Windows Server 2022
#>

[CmdletBinding()]
param()

#==============================================================================
# CONSTANTES Y VARIABLES GLOBALES
#==============================================================================

$Script:Version = "1.0.0"
$Script:OverrideMode = $false

# Blacklists
$Script:BlacklistDomains = @(
    "localhost",
    "local",
    "invalid",
    "test",
    "example.com",
    "example.net",
    "example.org",
    "example.edu"
)

$Script:BlacklistIPs = @(
    "0.0.0.0",
    "255.255.255.255",
    "127.0.0.1",
    "127.0.0.53"
)

# Valores por defecto configurables
$Script:DefaultTTL = New-TimeSpan -Days 7
$Script:DefaultRefresh = New-TimeSpan -Days 7
$Script:DefaultRetry = New-TimeSpan -Days 1
$Script:DefaultExpire = New-TimeSpan -Days 28
$Script:DefaultNegativeCache = New-TimeSpan -Days 7

#==============================================================================
# FUNCIONES DE UTILIDAD
#==============================================================================

function Write-ColorOutput {
    param(
        [Parameter(Mandatory=$true)]
        [string]$Message,
        
        [Parameter(Mandatory=$true)]
        [ValidateSet('Success', 'Error', 'Info')]
        [string]$Type
    )
    
    switch ($Type) {
        'Success' { Write-Host "[OK] $Message" -ForegroundColor Green }
        'Error'   { Write-Host "[ERROR] $Message" -ForegroundColor Red }
        'Info'    { Write-Host "[INFO] $Message" -ForegroundColor Yellow }
    }
}

function Test-BlacklistedDomain {
    param([string]$Domain)
    
    if ($Script:OverrideMode) { return $false }
    
    foreach ($blacklisted in $Script:BlacklistDomains) {
        if ($Domain -eq $blacklisted -or $Domain -like "*.$blacklisted") {
            return $true
        }
    }
    
    return $false
}

function Test-BlacklistedIP {
    param([string]$IP)
    
    if ($Script:OverrideMode) { return $false }
    
    if ($Script:BlacklistIPs -contains $IP) {
        return $true
    }
    
    # Verificar rangos multicast (224.0.0.0/4)
    $octets = $IP -split '\.'
    $firstOctet = [int]$octets[0]
    
    if ($firstOctet -ge 224 -and $firstOctet -le 239) {
        return $true
    }
    
    # Verificar rango loopback (127.0.0.0/8)
    if ($firstOctet -eq 127) {
        return $true
    }
    
    return $false
}

function Test-ValidIP {
    param([string]$IP)
    
    if ($Script:OverrideMode) { return $true }
    
    try {
        $ipObj = [System.Net.IPAddress]::Parse($IP)
        
        if (Test-BlacklistedIP -IP $IP) {
            return $false
        }
        
        return $true
    }
    catch {
        return $false
    }
}

function Test-ValidDomain {
    param([string]$Domain)
    
    if ($Script:OverrideMode) { return $true }
    
    # Regex RFC-compliant
    $regex = '^([a-zA-Z0-9]([a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,}$'
    
    if ($Domain -notmatch $regex) {
        return $false
    }
    
    if (Test-BlacklistedDomain -Domain $Domain) {
        return $false
    }
    
    return $true
}

function Get-ReverseZoneFromIP {
    param([string]$IP)
    
    $octets = $IP -split '\.'
    return "$($octets[2]).$($octets[1]).$($octets[0]).in-addr.arpa"
}

function Get-ReversePTRName {
    param([string]$IP)
    
    $octets = $IP -split '\.'
    return $octets[3]
}

#==============================================================================
# GESTIÓN DE RED
#==============================================================================

function Get-NetworkAdapters {
    Write-ColorOutput -Message "Adaptadores de red disponibles:" -Type Info
    Get-NetAdapter | Where-Object { $_.Status -eq 'Up' } | ForEach-Object {
        Write-Host "  $($_.Name) - $($_.InterfaceDescription)"
    }
}

function Test-StaticIP {
    param([string]$AdapterName)
    
    $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
    if (-not $adapter) { return $false }
    
    $ipConfig = Get-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
    
    if ($ipConfig -and $ipConfig.PrefixOrigin -eq 'Manual') {
        return $true
    }
    
    return $false
}

function Set-StaticIPConfiguration {
    param(
        [string]$AdapterName,
        [string]$IPAddress,
        [int]$PrefixLength,
        [string]$DNS
    )
    
    if (-not (Test-ValidIP -IP $IPAddress)) {
        Write-ColorOutput -Message "IP inválida o en blacklist: $IPAddress" -Type Error
        return $false
    }
    
    if (-not (Test-ValidIP -IP $DNS)) {
        Write-ColorOutput -Message "DNS inválida: $DNS" -Type Error
        return $false
    }
    
    $adapter = Get-NetAdapter -Name $AdapterName -ErrorAction SilentlyContinue
    if (-not $adapter) {
        Write-ColorOutput -Message "Adaptador $AdapterName no encontrado" -Type Error
        return $false
    }
    
    try {
        Write-ColorOutput -Message "Configurando IP estática en $AdapterName..." -Type Info
        
        # Remover configuración existente
        Remove-NetIPAddress -InterfaceIndex $adapter.ifIndex -AddressFamily IPv4 -Confirm:$false -ErrorAction SilentlyContinue
        
        # Configurar nueva IP
        New-NetIPAddress -InterfaceIndex $adapter.ifIndex -IPAddress $IPAddress -PrefixLength $PrefixLength -AddressFamily IPv4 | Out-Null
        
        # Configurar DNS
        Set-DnsClientServerAddress -InterfaceIndex $adapter.ifIndex -ServerAddresses $DNS
        
        Write-ColorOutput -Message "IP estática configurada: $IPAddress/$PrefixLength" -Type Success
        return $true
    }
    catch {
        Write-ColorOutput -Message "Error al configurar IP: $_" -Type Error
        return $false
    }
}

#==============================================================================
# INSTALACIÓN Y CONFIGURACIÓN DE DNS
#==============================================================================

function Install-DNSServerRole {
    $dnsInstalled = Get-WindowsFeature -Name DNS | Where-Object { $_.Installed }
    
    if ($dnsInstalled) {
        Write-ColorOutput -Message "DNS Server ya está instalado" -Type Info
        return $true
    }
    
    try {
        Write-ColorOutput -Message "Instalando DNS Server..." -Type Info
        Install-WindowsFeature -Name DNS -IncludeManagementTools | Out-Null
        Write-ColorOutput -Message "DNS Server instalado correctamente" -Type Success
        return $true
    }
    catch {
        Write-ColorOutput -Message "Error al instalar DNS Server: $_" -Type Error
        return $false
    }
}

function Add-DNSFirewallRule {
    Write-ColorOutput -Message "Configurando firewall..." -Type Info
    
    $rules = Get-NetFirewallRule -DisplayName "DNS*" -ErrorAction SilentlyContinue
    
    if (-not $rules) {
        New-NetFirewallRule -DisplayName "DNS (UDP-In)" -Direction Inbound -Protocol UDP -LocalPort 53 -Action Allow | Out-Null
        New-NetFirewallRule -DisplayName "DNS (TCP-In)" -Direction Inbound -Protocol TCP -LocalPort 53 -Action Allow | Out-Null
        Write-ColorOutput -Message "Reglas de firewall creadas" -Type Success
    }
    else {
        Write-ColorOutput -Message "Reglas de firewall ya existen" -Type Info
    }
}

function Start-DNSServerService {
    try {
        Add-DNSFirewallRule
        Start-Service DNS -ErrorAction Stop
        Set-Service DNS -StartupType Automatic
        Write-ColorOutput -Message "Servicio DNS iniciado" -Type Success
        return $true
    }
    catch {
        Write-ColorOutput -Message "Error al iniciar DNS: $_" -Type Error
        return $false
    }
}

#==============================================================================
# GESTIÓN DE ZONAS DNS
#==============================================================================

function Test-DNSZoneExists {
    param([string]$ZoneName)
    
    $zone = Get-DnsServerZone -Name $ZoneName -ErrorAction SilentlyContinue
    return ($null -ne $zone)
}

function New-DNSForwardZone {
    param(
        [string]$ZoneName,
        [string]$IPAddress,
        [timespan]$TTL = $Script:DefaultTTL,
        [timespan]$Refresh = $Script:DefaultRefresh,
        [timespan]$Retry = $Script:DefaultRetry,
        [timespan]$Expire = $Script:DefaultExpire,
        [timespan]$NegativeCache = $Script:DefaultNegativeCache
    )
    
    if (-not (Test-ValidDomain -Domain $ZoneName)) {
        Write-ColorOutput -Message "Dominio inválido o en blacklist: $ZoneName" -Type Error
        return $false
    }
    
    if (-not (Test-ValidIP -IP $IPAddress)) {
        Write-ColorOutput -Message "IP inválida o en blacklist: $IPAddress" -Type Error
        return $false
    }
    
    if (Test-DNSZoneExists -ZoneName $ZoneName) {
        Write-ColorOutput -Message "La zona $ZoneName ya existe" -Type Error
        return $false
    }
    
    try {
        # Crear zona primaria
        Add-DnsServerPrimaryZone -Name $ZoneName -ReplicationScope "None" -ZoneFile "$ZoneName.dns"
        
        # Configurar SOA
        Set-DnsServerZoneAging -Name $ZoneName -Aging $false
        
        # Añadir registro NS
        Add-DnsServerResourceRecordA -ZoneName $ZoneName -Name "ns" -IPv4Address $IPAddress -TimeToLive $TTL
        
        # Añadir registro A para el dominio raíz
        Add-DnsServerResourceRecordA -ZoneName $ZoneName -Name "@" -IPv4Address $IPAddress -TimeToLive $TTL
        
        # Añadir registro A para www
        Add-DnsServerResourceRecordA -ZoneName $ZoneName -Name "www" -IPv4Address $IPAddress -TimeToLive $TTL
        
        Write-ColorOutput -Message "Zona $ZoneName creada correctamente" -Type Success
        return $true
    }
    catch {
        Write-ColorOutput -Message "Error al crear zona: $_" -Type Error
        return $false
    }
}

function New-DNSReverseZone {
    param(
        [string]$IPAddress,
        [string]$DomainName,
        [timespan]$TTL = $Script:DefaultTTL
    )
    
    if (-not (Test-ValidIP -IP $IPAddress)) {
        Write-ColorOutput -Message "IP inválida o en blacklist: $IPAddress" -Type Error
        return $false
    }
    
    $reverseZone = Get-ReverseZoneFromIP -IP $IPAddress
    $ptrName = Get-ReversePTRName -IP $IPAddress
    
    # Verificar si la zona inversa existe
    if (-not (Test-DNSZoneExists -ZoneName $reverseZone)) {
        try {
            Write-ColorOutput -Message "Creando zona inversa $reverseZone..." -Type Info
            Add-DnsServerPrimaryZone -NetworkID ($IPAddress -replace '\.\d+$', '.0/24') -ReplicationScope "None"
        }
        catch {
            Write-ColorOutput -Message "Error al crear zona inversa: $_" -Type Error
            return $false
        }
    }
    
    try {
        # Añadir registro PTR
        Add-DnsServerResourceRecordPtr -ZoneName $reverseZone -Name $ptrName -PtrDomainName "$DomainName." -TimeToLive $TTL
        
        Write-ColorOutput -Message "Zona inversa configurada correctamente" -Type Success
        return $true
    }
    catch {
        Write-ColorOutput -Message "Error al añadir registro PTR: $_" -Type Error
        return $false
    }
}

function Get-DNSZoneList {
    Write-ColorOutput -Message "Zonas DNS configuradas:" -Type Info
    Get-DnsServerZone | Where-Object { -not $_.IsAutoCreated } | ForEach-Object {
        Write-Host "  - $($_.ZoneName)"
    }
}

function Remove-DNSZoneByName {
    param([string]$ZoneName)
    
    if (-not (Test-ValidDomain -Domain $ZoneName)) {
        Write-ColorOutput -Message "Dominio inválido: $ZoneName" -Type Error
        return $false
    }
    
    if (-not (Test-DNSZoneExists -ZoneName $ZoneName)) {
        Write-ColorOutput -Message "La zona $ZoneName no existe" -Type Error
        return $false
    }
    
    try {
        Remove-DnsServerZone -Name $ZoneName -Force
        Write-ColorOutput -Message "Zona $ZoneName eliminada" -Type Success
        return $true
    }
    catch {
        Write-ColorOutput -Message "Error al eliminar zona: $_" -Type Error
        return $false
    }
}

function Add-DNSResourceRecord {
    param(
        [string]$ZoneName,
        [string]$HostName,
        [string]$Type,
        [string]$Value
    )
    
    if (-not (Test-DNSZoneExists -ZoneName $ZoneName)) {
        Write-ColorOutput -Message "La zona $ZoneName no existe" -Type Error
        return $false
    }
    
    try {
        switch ($Type.ToUpper()) {
            'A' {
                if (-not (Test-ValidIP -IP $Value)) {
                    Write-ColorOutput -Message "IP inválida: $Value" -Type Error
                    return $false
                }
                Add-DnsServerResourceRecordA -ZoneName $ZoneName -Name $HostName -IPv4Address $Value
            }
            'CNAME' {
                Add-DnsServerResourceRecordCName -ZoneName $ZoneName -Name $HostName -HostNameAlias "$Value."
            }
            default {
                Write-ColorOutput -Message "Tipo de registro no soportado: $Type" -Type Error
                return $false
            }
        }
        
        Write-ColorOutput -Message "Registro $HostName ($Type) añadido a $ZoneName" -Type Success
        return $true
    }
    catch {
        Write-ColorOutput -Message "Error al añadir registro: $_" -Type Error
        return $false
    }
}

function Show-DNSZone {
    param([string]$ZoneName)
    
    if (-not (Test-DNSZoneExists -ZoneName $ZoneName)) {
        Write-ColorOutput -Message "La zona $ZoneName no existe" -Type Error
        return $false
    }
    
    Write-ColorOutput -Message "Contenido de la zona $ZoneName :" -Type Info
    Get-DnsServerResourceRecord -ZoneName $ZoneName | Format-Table -AutoSize
}

#==============================================================================
# VALIDACIÓN Y PRUEBAS
#==============================================================================

function Test-DNSResolution {
    param([string]$Domain)
    
    Write-ColorOutput -Message "Probando resolución de $Domain..." -Type Info
    
    try {
        $result = Resolve-DnsName -Name $Domain -Server 127.0.0.1 -ErrorAction Stop
        Write-ColorOutput -Message "Resolución exitosa: $Domain -> $($result.IPAddress)" -Type Success
        return $true
    }
    catch {
        Write-ColorOutput -Message "No se pudo resolver $Domain" -Type Error
        return $false
    }
}

function Test-DNSReverseResolution {
    param([string]$IPAddress)
    
    Write-ColorOutput -Message "Probando resolución inversa de $IPAddress..." -Type Info
    
    try {
        $result = Resolve-DnsName -Name $IPAddress -Server 127.0.0.1 -Type PTR -ErrorAction Stop
        Write-ColorOutput -Message "Resolución inversa exitosa: $IPAddress -> $($result.NameHost)" -Type Success
        return $true
    }
    catch {
        Write-ColorOutput -Message "No se pudo resolver inversamente $IPAddress" -Type Error
        return $false
    }
}

function Get-DNSServerStatus {
    $service = Get-Service DNS -ErrorAction SilentlyContinue
    
    if ($service.Status -eq 'Running') {
        Write-ColorOutput -Message "DNS Server está en ejecución" -Type Success
        $service | Format-List Name, Status, StartType
        return $true
    }
    else {
        Write-ColorOutput -Message "DNS Server no está en ejecución" -Type Error
        return $false
    }
}

#==============================================================================
# FUNCIÓN DE AYUDA
#==============================================================================

function Show-Help {
    @"
DNS Server Manager v$($Script:Version) - Windows Server 2022

USO: .\dns_manager.ps1 -Command <COMANDO> [-Override] [OPCIONES]

INSTALACIÓN:
  -Command Install -Adapter <NOMBRE> [-IP <IP>] [-PrefixLength <N>]
                                                Instala y configura DNS Server

RED:
  -Command ListAdapters                         Lista adaptadores de red
  -Command CheckStaticIP -Adapter <NOMBRE>      Verifica IP estática
  -Command SetStaticIP -Adapter <NOMBRE> -IP <IP> -PrefixLength <N> -DNS <DNS>
                                                Configura IP estática

ZONAS:
  -Command CreateZone -Domain <DOMINIO> -IP <IP> [-TTL <segundos>]
                                                Crea zona DNS
  -Command CreateReverseZone -IP <IP> -Domain <DOMINIO>
                                                Crea zona inversa (PTR)
  -Command ListZones                            Lista zonas
  -Command ShowZone -Domain <DOMINIO>           Muestra contenido de zona
  -Command DeleteZone -Domain <DOMINIO>         Elimina zona

REGISTROS:
  -Command AddRecord -Domain <DOMINIO> -HostName <HOST> -Type <A|CNAME> -Value <VALOR>
                                                Añade registro a zona

VALIDACIÓN:
  -Command Test -Domain <DOMINIO>               Prueba resolución DNS
  -Command TestReverse -IP <IP>                 Prueba resolución inversa
  -Command Status                               Estado del servicio

  -Command Help                                 Muestra esta ayuda

OVERRIDE:
  -Override                                     Omite validaciones y blacklist

VALORES POR DEFECTO:
  TTL: 604800s (7 días)
  Refresh: 604800s (7 días)
  Retry: 86400s (1 día)
  Expire: 2419200s (28 días)
  Negative: 604800s (7 días)

"@
}

#==============================================================================
# FUNCIÓN PRINCIPAL
#==============================================================================

function Invoke-DNSManager {
    param(
        [Parameter(Mandatory=$false)]
        [string]$Command,
        
        [Parameter(Mandatory=$false)]
        [switch]$Override,
        
        [Parameter(Mandatory=$false)]
        [string]$Adapter,
        
        [Parameter(Mandatory=$false)]
        [string]$IP,
        
        [Parameter(Mandatory=$false)]
        [int]$PrefixLength = 24,
        
        [Parameter(Mandatory=$false)]
        [string]$DNS,
        
        [Parameter(Mandatory=$false)]
        [string]$Domain,
        
        [Parameter(Mandatory=$false)]
        [string]$HostName,
        
        [Parameter(Mandatory=$false)]
        [string]$Type,
        
        [Parameter(Mandatory=$false)]
        [string]$Value,
        
        [Parameter(Mandatory=$false)]
        [int]$TTL
    )
    
    if ($Override) {
        $Script:OverrideMode = $true
    }
    
    switch ($Command.ToLower()) {
        'help' {
            Show-Help
        }
        'install' {
            if (-not $Adapter) {
                Write-ColorOutput -Message "Se requiere -Adapter" -Type Error
                return
            }
            
            Install-DNSServerRole
            
            if ($IP) {
                Set-StaticIPConfiguration -AdapterName $Adapter -IPAddress $IP -PrefixLength $PrefixLength -DNS $DNS
            }
            
            Start-DNSServerService
        }
        'listadapters' {
            Get-NetworkAdapters
        }
        'checkstaticip' {
            if (-not $Adapter) {
                Write-ColorOutput -Message "Se requiere -Adapter" -Type Error
                return
            }
            
            if (Test-StaticIP -AdapterName $Adapter) {
                Write-ColorOutput -Message "IP estática configurada en $Adapter" -Type Success
            }
            else {
                Write-ColorOutput -Message "No hay IP estática en $Adapter" -Type Info
            }
        }
        'setstaticip' {
            if (-not $Adapter -or -not $IP -or -not $DNS) {
                Write-ColorOutput -Message "Se requieren -Adapter, -IP y -DNS" -Type Error
                return
            }
            
            Set-StaticIPConfiguration -AdapterName $Adapter -IPAddress $IP -PrefixLength $PrefixLength -DNS $DNS
        }
        'createzone' {
            if (-not $Domain -or -not $IP) {
                Write-ColorOutput -Message "Se requieren -Domain y -IP" -Type Error
                return
            }
            
            if ($TTL) {
                $ttlTimespan = New-TimeSpan -Seconds $TTL
                New-DNSForwardZone -ZoneName $Domain -IPAddress $IP -TTL $ttlTimespan
            }
            else {
                New-DNSForwardZone -ZoneName $Domain -IPAddress $IP
            }
        }
        'createrversezone' {
            if (-not $IP -or -not $Domain) {
                Write-ColorOutput -Message "Se requieren -IP y -Domain" -Type Error
                return
            }
            
            New-DNSReverseZone -IPAddress $IP -DomainName $Domain
        }
        'listzones' {
            Get-DNSZoneList
        }
        'showzone' {
            if (-not $Domain) {
                Write-ColorOutput -Message "Se requiere -Domain" -Type Error
                return
            }
            
            Show-DNSZone -ZoneName $Domain
        }
        'deletezone' {
            if (-not $Domain) {
                Write-ColorOutput -Message "Se requiere -Domain" -Type Error
                return
            }
            
            Remove-DNSZoneByName -ZoneName $Domain
        }
        'addrecord' {
            if (-not $Domain -or -not $HostName -or -not $Type -or -not $Value) {
                Write-ColorOutput -Message "Se requieren -Domain, -HostName, -Type y -Value" -Type Error
                return
            }
            
            Add-DNSResourceRecord -ZoneName $Domain -HostName $HostName -Type $Type -Value $Value
        }
        'test' {
            if (-not $Domain) {
                Write-ColorOutput -Message "Se requiere -Domain" -Type Error
                return
            }
            
            Test-DNSResolution -Domain $Domain
            Test-DNSResolution -Domain "www.$Domain"
        }
        'testreverse' {
            if (-not $IP) {
                Write-ColorOutput -Message "Se requiere -IP" -Type Error
                return
            }
            
            Test-DNSReverseResolution -IPAddress $IP
        }
        'status' {
            Get-DNSServerStatus
        }
        default {
            Show-Help
        }
    }
}

# Exportar función principal
Export-ModuleMember -Function Invoke-DNSManager

# Si se ejecuta directamente
if ($MyInvocation.InvocationName -ne '.') {
    Invoke-DNSManager @PSBoundParameters
}