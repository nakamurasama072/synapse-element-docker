#!/bin/bash

set -euo pipefail

# Colored outputs
log() {
  echo "[INFO] $1"
}

hint() {
  echo -e "\033[36m[NOTE] $1\033[0m"
}

warning() {
  echo -e "\033[33m[WARNING] $1\033[0m"
}

fail() {
  echo -e "\033[31m[ERROR] $1\033[0m" >&2
  exit 1
}

# check if user is root
check_root_permission() {
  if [[ "${EUID}" -ne 0 ]]; then
    fail "This script must be run with sudo/root privileges (example: sudo bash setup.sh)."
  fi
}

# verify if docker is installed
verify_docker_installation() {
  log "Verifying existing docker installation..."
  # I did not use "docker --version" here as some admins may use "alias docker=podman" in .*shrc
  if command -v docker &> /dev/null; then
    log "Docker is installed."
  else
    log "Unable to find existing installation of docker."
    hint "To install docker, please read https://docs.docker.com/engine/install for more information."
    fail "Docker not found on this host. Please install it first."
  fi
}

# verify firewall installation
verify_firewall_installation() {
  log "Verifying firewall installation..."
  if command -v ufw &> /dev/null; then
    log "ufw detected (Debian/Ubuntu)."
    FIREWALL_MANAGER="ufw"
  elif command -v firewall-cmd &> /dev/null; then
    log "firewall-cmd detected (RHEL/CentOS)."
    FIREWALL_MANAGER="firewall-cmd"
  else
    warning "No supported firewall (ufw/firewall-cmd) found. Firewall rules will be skipped."
    FIREWALL_MANAGER="none"
  fi
}

# create a custom docker volume for the Synapse image
# This is required by the image in newer versions, and if you follow the old turtorials
# (i.e. use directories), you will find the container "exited"
create_synapse_docker_volume() {
  # the path must exist
  log "Creating docker volume for Synapse image..."

  # Delete the existing volume to prevent "file not found" error
  if docker volume inspect "$2" >/dev/null 2>&1; then
    warning "Docker volume with the same name detected. Wiping it out..."
    docker volume rm $2
  fi

  docker volume create \
  --driver local \
  --opt type=none \
  --opt o=bind \
  --opt device=$1 \
  $2

  log "Successfully created the volume at path $1."
}

# generate home-server configuration file
generate_synapse_config() {
  # TODO: Use mirrors when unable to pull from docker.io (for users in China mainland)
  # You need to change the first argument if you want to use the old command!
  # docker run -it --rm \
  # -v $1:/data \
  # -e SYNAPSE_SERVER_NAME=$2 \
  # -e SYNAPSE_REPORT_STATS=no \
  # matrixdotorg/synapse:latest generate

  # DO NOT CHANGE /data!
  docker run -it --rm \
  --mount type=volume,src=$1,dst=/data \
  -e SYNAPSE_SERVER_NAME=$2 \
  -e SYNAPSE_REPORT_STATS=no \
  matrixdotorg/synapse:latest generate
}

# change directory to designated path
change_directory() {
  # TODO: add support for relative paths
  local path="$1"
  log "Changing directory to ${path}..."

  # if path does not exist
  if [[ ! -d "${path}" ]]; then
    warning "${path} does not exist. Creating..."
    mkdir -p "${path}"
  fi

  cd "${path}" || fail "Failed to change directory to ${path}. Please check if the path is correct and you have permission to access it."
}

# get installation path of synapse
get_synapse_installation_path() {
  local destination
  hint "Synapse will be installed to /opt/matrix/synapse/data by default." >&2
  hint "In new versions of Synapse image, the use of docker volume is necessary, so it will be created later." >&2
  read -r -p "Please enter the absolute (full) path you wish to install synapse (optional): " destination

  # TODO: Validate input
  # No input, use default installation path instead
  if [[ -z "${destination}" ]]; then
    destination="/opt/matrix/synapse/data"
  fi

  echo "$destination"
}

# get installation path of synapse database (if using postgresql)
get_postgresql_installation_path() {
  local db_destination
  hint "If you would like to use PostgreSQL as the database, you need to specify its image volume path." >&2
  hint "By default it will be installed to /opt/matrix/synapse/postgresql." >&2
  read -r -p "Please enter the absolute (full) path you wish to install synapse (optional): " db_destination

  # No input, use default installation path instead
  if [[ -z "${db_destination}" ]]; then
    db_destination="/opt/matrix/synapse/postgresql"
  fi

  echo "$db_destination"
}

# get the name of docker volume
get_docker_volume_name() {
  local volume_name
  hint "The script would like to know if you want to use a different name for the docker volume (default: synapse-data)." >&2
  hint "You can make something up here or skip it if you are unsure, as it is for professional users or developers." >&2
  warning "This will wipe out the volume with the same name you've provided if applicable!" >&2
  read -r -p "Please specify the name of docker volume for Synapse image (optional):" volume_name

  # No input, use default volume name instead
  if [[ -z "${volume_name}" ]]; then
    volume_name="synapse-data"
  fi

  echo "$volume_name"
}

# get name of synapse server
get_server_name() {
  local server_name
  hint "You must specify a name for your server. It should be an FQDN (Fully Qualified Domain Name), e.g. synapse.testinst.net" >&2
  hint "Please note that you cannot change your server name after generating the configuration file. If you want to change it, a regeneration is mandatory." >&2
  read -r -p "Please enter the name of your server: " server_name

  # Empty name
  if [[ -z "${server_name}" ]]; then
    fail "No server name specified. Please run the script again for setup."
  fi

  # Invalid server name
  if ! [[ "${server_name}" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,}$ ]]; then
		fail "Invalid server name '${server_name}'. Use lowercase letters (a-z), numbers (0-9), hyphen (-) or dot (.)."
	fi

  echo "${server_name}"
}

# get the port that synapse will run on
get_running_port() {
  local port
  hint "The script is now attempting to set up the running port for synapse." >&2
  read -r -p "Please enter the port that synapse will run on (default: 8008): " port

  # No input, use default port instead
  if [[ -z "${port}" ]]; then
    port=8008
  elif ! [[ "${port}" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
    fail "Invalid port '${port}'. Please enter a number between 1 and 65535."
  fi

  echo "${port}"
}

# Add enable_registration configuration to homeserver.yaml
enable_registration() {
  sed -i '/# vim:ft=yaml/i \
enable_registration: true\
enable_registration_without_verification: true' "$1/homeserver.yaml"
}

# Get the database backend for synapse
get_database_type() {
  local database_type

  hint "Select the database backend for synapse: sqlite (default) or postgresql." >&2
  hint "SQLite is lightweight and easy to setup and use, but it cannot handle large amounts of requests by design." >&2
  hint "In contrast, PostgreSQL is able to process large amount of requests but heavier, costing more resources." >&2
  hint "If you are testing installation for the first time, use SQLite; however, if you are setting up a instance for your family, then it's better to use PostgreSQL." >&2
  hint "Do note that you CANNOT change the database after confirmation."
  read -r -p "Please enter the database backend [sqlite/postgresql] (default: sqlite): " database_type

  if [[ -z "${database_type}" ]]; then
    database_type="sqlite"
  fi

  case "${database_type,,}" in
    sqlite)
      echo "sqlite"
      ;;
    postgresql|postgres)
      echo "postgresql"
      ;;
    *)
      fail "Invalid database backend '${database_type}'. Please choose sqlite or postgresql."
      ;;
  esac
}

# Replace Synapse's generated SQLite configuration with PostgreSQL settings.
configure_postgresql() {
  local homeserver_config="$1/homeserver.yaml"
  local temporary_config="${homeserver_config}.tmp"

  [[ -f "${homeserver_config}" ]] || fail "Unable to find ${homeserver_config}."

  awk '
    BEGIN {
      replacement = "database:\n  name: psycopg2\n  args:\n    user: synapse\n    password: synapse\n    database: synapse\n    host: db\n    cp_min: 5\n    cp_max: 10"
    }
    /^database:/ && !replaced {
      print replacement
      in_database = 1
      replaced = 1
      next
    }
    in_database && /^[^[:space:]#]/ {
      in_database = 0
    }
    !in_database {
      print
    }
    END {
      if (!replaced) {
        print replacement
      }
    }
  ' "${homeserver_config}" > "${temporary_config}" || fail "Failed to configure PostgreSQL in homeserver.yaml."

  mv "${temporary_config}" "${homeserver_config}" || fail "Failed to save PostgreSQL configuration."
}

# Element Web is temporarily disabled because its image currently has an issue.
# get_element_web_port() {
#   local port
#
#   hint "The script is now attempting to set up the running port for element-web." >&2
#   read -r -p "Please enter the port that element-web will run on (default: 8009): " port
#
#   if [[ -z "${port}" ]]; then
#     port=8009
#   elif ! [[ "${port}" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
#     fail "Invalid port '${port}'. Please enter a number between 1 and 65535."
#   fi
#
#   echo "${port}"
# }

# Ensure a host port is not already in use
check_port_availability() {
  local port="$1"
  local service_name="$2"

  log "Checking if port ${port} is available for ${service_name}..."

  # Using ss
  if command -v ss &> /dev/null; then
    if ss -ltnH | awk '{print $4}' | grep -Eq "(:|\])${port}$"; then
      fail "Port ${port} is already in use on this host. Please choose another port for ${service_name}."
    fi
  # No ss, using netstat as fallback
  elif command -v netstat &> /dev/null; then
    if netstat -ltn 2>/dev/null | awk '{print $4}' | grep -Eq "(:|\])${port}$"; then
      fail "Port ${port} is already in use on this host. Please choose another port for ${service_name}."
    fi
  else
    warning "Unable to verify whether port ${port} is in use (missing ss/netstat). Continuing without occupancy check."
  fi
}

# Open firewall ports for Synapse
open_firewall_ports() {
  local synapse_port="$1"
  # local element_port="$2"

  # firewall not found or unsupported (e.g. iptables), skip firewall configuration
  if [[ "${FIREWALL_MANAGER}" == "none" ]]; then
    warning "Skipping firewall rules: no or unsupported firewall found."
    return
  fi

  log "Opening port ${synapse_port}/tcp and 8448/tcp for synapse..."
  # log "Opening port ${element_port}/tcp for element-web..."

  # ufw
  if [[ "${FIREWALL_MANAGER}" == "ufw" ]]; then
    ufw allow "${synapse_port}/tcp" || fail "Failed to open port ${synapse_port} with ufw."
    ufw allow 8448/tcp || fail "Failed to open port 8448 with ufw." # Federation port for synapse
    # ufw allow "${element_port}/tcp" || fail "Failed to open port ${element_port} with ufw."
  # firewall-cmd
  elif [[ "${FIREWALL_MANAGER}" == "firewall-cmd" ]]; then
    firewall-cmd --permanent --add-port="${synapse_port}/tcp" || fail "Failed to open port ${synapse_port} with firewall-cmd."
    firewall-cmd --permanent --add-port=8448/tcp || fail "Failed to open port 8448 with firewall-cmd." # Federation port for synapse
    # firewall-cmd --permanent --add-port="${element_port}/tcp" || fail "Failed to open port ${element_port} with firewall-cmd."
    firewall-cmd --reload || fail "Failed to reload firewall rules."
  fi

  log "Firewall ports opened successfully."
}

# # Generate the synapse config.json file as new versions will not generate it on-the-fly
# generate_config_file() {
#   cat <<EOF > "$1/config.json"
# {
#   "default_server_config": {
#     "m.homeserver": {
#       "base_url": "http://localhost:$3",
#       "server_name": "$2"
#     }
#   },
#   "disable_custom_urls": false,
#   "disable_guests": false,
#   "brand": "Element"
# }
# EOF
# }

# Generate docker-compose.yaml for Synapse and the selected database backend.
generate_docker_compose() {
  # TODO: Change placeholder
  cat <<EOF > "$5/docker-compose.yaml"
# version: "3.3"
# Please refer to: https://blog.laoda.de/archives/docker-compose-install-matrix-element
# Reminder: You might need a translator for reading this site.

services:
  synapse:
    image: "matrixdotorg/synapse:latest"
    container_name: "synapse"
    restart: unless-stopped
    ports:
      - $2:8008
    volumes:
      - $1:/data
      # - $6/config.json:/app/config.json:ro
EOF

  if [[ "$3" == "postgresql" ]]; then
    cat <<EOF >> "$5/docker-compose.yaml"
    depends_on:
      - db
  db:
    image: "postgres:17"
    container_name: "synapse-postgresql-17"
    restart: unless-stopped
    environment:
      - POSTGRES_USER=synapse
      - POSTGRES_PASSWORD=synapse
      - POSTGRES_DB=synapse
      - POSTGRES_INITDB_ARGS=--encoding='UTF8' --lc-collate='C' --lc-ctype='C'
    volumes:
      - "$4:/var/lib/postgresql/17/main/"
EOF
  fi

  cat <<EOF >> "$5/docker-compose.yaml"
  # Element Web is temporarily disabled because its image currently has an issue.
  # element-web:
  #   ports:
  #     - "ELEMENT_PORT_ARGS_PLACEHOLDER:80"
  #   image: vectorim/element-web
  #   container_name: "element-web"
  #   restart: unless-stopped
volumes:
  $1:
    external: true
EOF
}

# Start docker containers using docker compose or docker-compose (fallback)
start_docker_containers() {
  if command -v docker-compose &> /dev/null; then
    docker-compose up -d
  elif command -v docker &> /dev/null; then
    docker compose up -d
  else
    fail "docker-compose or docker is not installed. Please install it first and run the script again."
  fi
}

# The main function.
main() {
  hint "Welcome to the setup script for synapse and element-web docker containers!"
  hint "This script will guide you through the setup process and generate necessary configuration files for synapse and element-web. Please follow the instructions and provide the required information when prompted."
  hint "Please note that this script may not stop in a few cases when you provide invalid input. Please exit the script manually and run it again with correct input if you encounter such issue."
  hint "Before we start, please make sure that your basic firewall configuration is properly set up."
  log "Verifying that you are root..."
  check_root_permission
  verify_docker_installation
  verify_firewall_installation

  # Generate configuration file for synapse
  synapse_destination="$(get_synapse_installation_path)"
  server_name="$(get_server_name)"
  synapse_volume_name="$(get_docker_volume_name)"
  change_directory "${synapse_destination}"
  create_synapse_docker_volume "${synapse_destination}" "${synapse_volume_name}"
  generate_synapse_config "${synapse_volume_name}" "${server_name}"

  # Additional configuration for synapse
  running_port="$(get_running_port)"
  database_type="$(get_database_type)"
  enable_registration "${synapse_destination}"
  if [[ "${database_type}" == "postgresql" ]]; then
    postgres_path="$(get_postgresql_installation_path)"
    configure_postgresql "${synapse_destination}"
  fi

  # element_web_port="$(get_element_web_port)"
  if [[ "${running_port}" == 8448 ]]; then
    fail "Port conflict detected: synapse's federation port (8448) cannot be used as its running port. Please choose another port for synapse."
  fi
  check_port_availability "${running_port}" "synapse"
  # check_port_availability "${element_web_port}" "element-web"
  open_firewall_ports "${running_port}"

  # Generate docker-compose.yaml file for Synapse and the selected database backend.
  log "Generating docker-compose.yaml file for synapse..."
  database_path="${synapse_destination}"
  if [[ "${database_type}" == "postgresql" ]]; then
    database_path="${postgres_path}"
  fi
  generate_docker_compose "${synapse_volume_name}" "${running_port}" "${database_type}" "${database_path}" "${synapse_destination}"
  log "Generation complete. Now attempting to start synapse using docker-compose..."
  # Start Synapse using docker-compose.
  start_docker_containers
}

# Executes from here
main "$@"
