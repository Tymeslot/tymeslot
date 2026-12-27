#!/bin/bash
# build-docker.sh - Build and run Tymeslot Docker container
#
# This script:
#   1. Validates that a .env configuration file exists
#   2. Loads and validates all required environment variables from .env
#   3. Builds a Docker image using Dockerfile.docker
#   4. Optionally runs the Docker container with --env-file .env
#
# Required .env variables:
#   - PHX_HOST
#
# Optional .env variables:
#   - SECRET_KEY_BASE (64+ chars; without it the container generates one on
#     first start and keeps it in /app/data/.secret_key_base)
#   - POSTGRES_PASSWORD (only needed for an external database; without it the
#     embedded one generates a random password on first start and keeps it in
#     /app/data/.postgres_password)
#
# Run this script from anywhere — it always operates relative to its own
# directory.

set -e  # Exit on any error

# Always run from the repository root (where this script lives)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

echo "========================================"
echo "Building Tymeslot Docker container"
echo "========================================"
echo ""

# ==================== SECTION 1: Environment File Validation ====================
# Check if .env file exists, as it's required for configuration
if [ ! -f .env ]; then
    echo "========================================"
    echo "✗ ERROR: .env file not found!"
    echo "========================================"
    echo ""
    echo "Please copy .env.example to .env and fill in required values:"
    echo ""
    echo "  cp .env.example .env"
    echo "  nano .env  # Edit the file"
    echo "========================================"
    exit 1
fi

echo "✓ Found .env file"

# ==================== SECTION 2: Load Environment Variables ====================
# Source the .env file to make variables available to this script
# set -a exports all variables automatically, set +a turns it off
echo "Loading environment variables from .env..."
set -a  # Export all variables
source .env
set +a  # Stop exporting
echo "✓ Environment variables loaded"

# ==================== SECTION 3: Validate Required Variables ====================
# Collect any missing required environment variables in an array
echo ""
echo "Validating required environment variables..."
MISSING_VARS=()

# SECRET_KEY_BASE is optional, because the container generates one when it is
# empty. One that is set needs at least 64 characters for Phoenix security.
if [ -n "$SECRET_KEY_BASE" ] && [ ${#SECRET_KEY_BASE} -lt 64 ]; then
    echo "========================================"
    echo "✗ ERROR: SECRET_KEY_BASE too short!"
    echo "========================================"
    echo ""
    echo "Current length: ${#SECRET_KEY_BASE} characters"
    echo "Required: At least 64 characters"
    echo ""
    echo "Generate a proper key with:"
    echo "  openssl rand -base64 64 | tr -d '\\n'"
    echo "========================================"
    exit 1
fi

# Check PHX_HOST: required for Phoenix to know its hostname
if [ -z "$PHX_HOST" ]; then
    MISSING_VARS+=("PHX_HOST")
fi

# POSTGRES_PASSWORD is optional: only needed when connecting to an external
# database. Without it, the embedded database generates a random password on
# first start and keeps it in /app/data/.postgres_password.

# If any variables are missing, report them and exit
if [ ${#MISSING_VARS[@]} -ne 0 ]; then
    echo "========================================"
    echo "✗ ERROR: Missing required environment variables!"
    echo "========================================"
    echo ""
    echo "Missing variables:"
    for var in "${MISSING_VARS[@]}"; do
        echo "  - $var"
    done
    echo ""
    echo "Please edit your .env file and set these variables."
    echo "========================================"
    exit 1
fi

echo "✓ All required environment variables validated"

# ==================== SECTION 4: Build Docker Image ====================
echo ""
echo "========================================"
echo "Building Docker image..."
echo "========================================"
echo ""

# Build the Docker image from Dockerfile.docker and tag it as 'tymeslot:local'
# Build context is the current directory (the repository root). The tag matches
# docker-compose.build.yml, and stays clear of the published luka1thb/tymeslot
# image that docker-compose.yml pulls.
docker build -f Dockerfile.docker -t tymeslot:local .

echo ""
echo "========================================"
echo "✓ Docker image built successfully!"
echo "========================================"

# ==================== SECTION 5: Interactive Container Startup ====================
# Ask the user if they want to start the container immediately
echo ""
read -p "Would you like to run Tymeslot now? (y/n): " -n 1 -r
echo ""

if [[ $REPLY =~ ^[Yy]$ ]]; then
    echo ""
    echo "========================================"
    echo "Starting Tymeslot container..."
    echo "========================================"
    echo ""

    # Clean up any existing container with the same name to avoid conflicts
    # This allows re-running the script without manual cleanup
    if docker ps -a -q -f name=tymeslot | grep -q .; then
        echo "Cleaning up existing Tymeslot container..."
        docker stop tymeslot >/dev/null 2>&1 || true
        docker rm tymeslot >/dev/null 2>&1 || true
        echo "✓ Cleanup completed"
    fi
    
    # Run the Docker container in detached mode with configuration
    # -d: Run in background (detached mode)
    # --name tymeslot: Name the container for easy reference
    # --restart: Start it again after a crash or a reboot, unless it was stopped by hand
    # -p: Map port 4000 (or PORT env var) from container to host
    # --env-file: Load all environment variables from .env file
    # -v: Mount Docker volumes for persistent data storage
    docker run -d \
        --name tymeslot \
        --restart unless-stopped \
        -p ${PORT:-4000}:${PORT:-4000} \
        --env-file .env \
        -v tymeslot_data:/app/data \
        -v tymeslot_pg:/var/lib/postgresql/data \
        tymeslot:local

    # Display startup information and helpful next steps
    echo ""
    echo "========================================"
    echo "✓ Tymeslot container started!"
    echo "========================================"
    echo ""
    echo "Access your application at:"
    echo "  http://$PHX_HOST:${PORT:-4000}"
    echo ""
    echo "Note: Please wait 30-60 seconds for:"
    echo "  - PostgreSQL initialization"
    echo "  - Database migrations"
    echo "  - Phoenix server startup"
    echo ""
    echo "Useful commands:"
    echo "  View logs:    docker logs -f tymeslot"
    echo "  Stop:         docker stop tymeslot"
    echo "  Restart:      docker restart tymeslot"
    echo "  Shell access: docker exec -it tymeslot /bin/bash"
    echo "========================================"
else
    # User chose not to run the container; provide manual run command
    echo ""
    echo "========================================"
    echo "✓ Build complete!"
    echo "========================================"
    echo ""
    echo "To run Tymeslot manually:"
    echo ""
    echo "Using docker run:"
    echo "  docker run -d --name tymeslot \\"
    echo "    --restart unless-stopped \\"
    echo "    -p ${PORT:-4000}:${PORT:-4000} \\"
    echo "    --env-file .env \\"
    echo "    -v tymeslot_data:/app/data \\"
    echo "    -v tymeslot_pg:/var/lib/postgresql/data \\"
    echo "    tymeslot:local"
    echo ""
    echo "Or using Docker Compose (recommended):"
    echo "  docker compose -f docker-compose.build.yml up -d"
    echo ""
    echo "========================================"
fi