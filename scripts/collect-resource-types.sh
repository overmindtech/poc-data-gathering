#!/usr/bin/env bash

# Terraform Resource Type Collection Script
# Collects all resource types in use within a Terraform repository and counts their frequency

set -o errexit
set -o nounset
set -o pipefail

# Default values
DEFAULT_OUTPUT_DIR="./resource-stats"
DEFAULT_EXCLUDE_DIRS=".terraform .git"

# Global variables
REPO_PATH=""
OUTPUT_DIR="$DEFAULT_OUTPUT_DIR"
EXCLUDE_DIRS="$DEFAULT_EXCLUDE_DIRS"

show_help() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS]

Collect Terraform resource types and their frequency counts from a local repository.

Required Options:
    --path PATH              Local path to Terraform repository

Optional Options:
    --output-dir PATH        Output directory for text file (default: $DEFAULT_OUTPUT_DIR)
    --exclude-dirs DIRS      Space-separated list of directories to exclude (default: "$DEFAULT_EXCLUDE_DIRS")
    -h, --help              Display this help message

Examples:
    # Analyze local repository
    $(basename "$0") --path /path/to/terraform/repo

    # Analyze current directory
    $(basename "$0") --path .

    # Custom output directory and exclusions
    $(basename "$0") --path ./my-terraform --output-dir ./stats --exclude-dirs ".terraform modules vendor"
EOF
}

parse_command_line() {
    while :; do
        case "${1:-}" in
            -h|--help)
                show_help
                exit 0
                ;;
            --path)
                if [[ -n "${2:-}" ]]; then
                    REPO_PATH="$2"
                    shift
                else
                    echo "ERROR: '--path' cannot be empty." >&2
                    show_help
                    exit 1
                fi
                ;;
            --output-dir)
                if [[ -n "${2:-}" ]]; then
                    OUTPUT_DIR="$2"
                    shift
                else
                    echo "ERROR: '--output-dir' cannot be empty." >&2
                    show_help
                    exit 1
                fi
                ;;
            --exclude-dirs)
                if [[ -n "${2:-}" ]]; then
                    EXCLUDE_DIRS="$2"
                    shift
                else
                    echo "ERROR: '--exclude-dirs' cannot be empty." >&2
                    show_help
                    exit 1
                fi
                ;;
            *)
                if [[ -n "${1:-}" ]]; then
                    echo "ERROR: Unknown option: $1" >&2
                    show_help
                    exit 1
                fi
                break
                ;;
        esac
        shift
    done

    # Validate required parameters
    if [[ -z "$REPO_PATH" ]]; then
        echo "ERROR: '--path' is required." >&2
        show_help
        exit 1
    fi
}

# Validate repository path
validate_repo_path() {
    if [[ ! -d "$REPO_PATH" ]]; then
        echo "ERROR: Repository path does not exist: $REPO_PATH" >&2
        exit 1
    fi

    # Check if there are any .tf files
    if ! find "$REPO_PATH" -maxdepth 3 -name "*.tf" -type f 2>/dev/null | grep -q .; then
        echo "WARNING: No .tf files found in repository path: $REPO_PATH" >&2
    fi
}

# Build find command with exclusions
build_find_command() {
    local find_cmd="find \"$REPO_PATH\" -name \"*.tf\" -type f"
    
    # Add exclusions for each directory
    for exclude_dir in $EXCLUDE_DIRS; do
        find_cmd="$find_cmd -not -path \"*/$exclude_dir/*\""
    done
    
    echo "$find_cmd"
}

# Extract resource types from Terraform files
collect_resource_types() {
    echo "Scanning Terraform files for resource types..."
    
    local find_cmd
    find_cmd=$(build_find_command)
    
    # Debug: show what files will be scanned
    if [[ "${DEBUG:-}" == "1" ]]; then
        echo "  Find command: $find_cmd"
        echo "  Files to scan:"
        eval "$find_cmd" | while read -r f; do
            echo "    $f"
        done
    fi
    
    local file_count=0
    local resource_count=0
    local resource_types=""
    
    # Determine module name from file path
    # Returns "root" for root-level files, or the module path (e.g., "modules/scenarios")
    get_module_name() {
        local file_path="$1"
        local rel_path="${file_path#$REPO_PATH/}"
        local rel_path="${rel_path#./}"
        
        # If file is in a modules/ subdirectory, extract the module path
        if [[ "$rel_path" == modules/* ]]; then
            # Extract up to the first directory after modules/
            # e.g., modules/scenarios/main.tf -> modules/scenarios
            # e.g., modules/scenarios/subdir/file.tf -> modules/scenarios
            local module_part="${rel_path#modules/}"
            local module_dir="${module_part%%/*}"
            echo "modules/$module_dir"
        else
            echo "root"
        fi
    }
    
    # Process each .tf file
    while IFS= read -r -d '' tf_file; do
        file_count=$((file_count + 1))
        
        # Determine which module this file belongs to
        local module_name
        module_name=$(get_module_name "$tf_file")
        
        # Extract resource blocks: resource "provider_type" "name" {
        # This regex matches: resource "TYPE" "NAME" {
        local file_resources
        file_resources=$(grep -E '^\s*resource\s+"[^"]+"\s+"[^"]+"' "$tf_file" 2>/dev/null || true)
        
        if [[ -n "$file_resources" ]]; then
            # Extract just the resource type (first quoted string after "resource")
            while IFS= read -r line; do
                # Extract resource type: resource "TYPE" "NAME"
                # Use awk to extract the second field (the type) from the quoted strings
                local resource_type
                resource_type=$(echo "$line" | awk -F'"' 'NF >= 4 {print $2}')
                
                if [[ -n "$resource_type" ]] && [[ "$resource_type" != "resource" ]]; then
                    # Store with module information: "module|resource_type"
                    resource_types="$resource_types${module_name}|${resource_type}"$'\n'
                    resource_count=$((resource_count + 1))
                fi
            done <<< "$file_resources"
        fi
    done < <(eval "$find_cmd -print0")
    
    echo "  Scanned $file_count .tf files"
    echo "  Found $resource_count resource declarations"
    
    # Count occurrences of each resource type
    local start_time
    start_time=$(date +%s)
    
    # Overall resource counts (across all modules)
    local overall_resource_types
    overall_resource_types=$(echo "$resource_types" | grep -v '^$' | cut -d'|' -f2)
    local resource_counts
    resource_counts=$(echo "$overall_resource_types" | sort | uniq -c | sort -rn)
    
    # Get list of modules
    local modules_list
    modules_list=$(echo "$resource_types" | grep -v '^$' | cut -d'|' -f1 | sort -u)
    
    local end_time
    end_time=$(date +%s)
    local duration=$((end_time - start_time))
    
    # Determine repository identifier
    local repo_identifier
    repo_identifier=$(basename "$REPO_PATH")
    
    # Count unique resource types
    local unique_count
    unique_count=$(echo "$overall_resource_types" | sort -u | wc -l | tr -d ' ')
    
    # Save to output file
    local output_file="$OUTPUT_DIR/$(basename "$repo_identifier" | tr '/' '-')-resource-types.txt"
    mkdir -p "$OUTPUT_DIR"
    
    # Write plain text output
    {
        echo "Terraform Resource Type Statistics"
        echo "==================================="
        echo ""
        echo "Repository: $repo_identifier"
        echo "Repository Path: $REPO_PATH"
        echo "Collection Timestamp: $(date -u +"%Y-%m-%d %H:%M:%S UTC")"
        echo ""
        echo "Parameters:"
        echo "  Excluded Directories: $EXCLUDE_DIRS"
        echo ""
        echo "Overall Statistics:"
        echo "  Files Scanned: $file_count"
        echo "  Total Resources: $resource_count"
        echo "  Unique Resource Types: $unique_count"
        echo "  Analysis Duration: ${duration}s"
        echo ""
        echo "Overall Resource Type Counts:"
        echo "-----------------------------"
        echo "$resource_counts" | awk '{printf "  %-50s %5d\n", $2, $1}'
        echo ""
        echo ""
        echo "Resource Type Counts by Module:"
        echo "==============================="
        echo ""
        
        # Process each module
        while IFS= read -r module; do
            if [[ -z "$module" ]]; then
                continue
            fi
            
            # Get resources for this module
            local module_resources
            module_resources=$(echo "$resource_types" | grep -v '^$' | grep "^${module}|" | cut -d'|' -f2)
            local module_count
            module_count=$(echo "$module_resources" | wc -l | tr -d ' ')
            local module_unique
            module_unique=$(echo "$module_resources" | sort -u | wc -l | tr -d ' ')
            
            # Count resource types in this module
            local module_resource_counts
            module_resource_counts=$(echo "$module_resources" | sort | uniq -c | sort -rn)
            
            echo "Module: $module"
            echo "  Total Resources: $module_count"
            echo "  Unique Resource Types: $module_unique"
            echo "  Resource Type Breakdown:"
            if [[ -n "$module_resource_counts" ]]; then
                echo "$module_resource_counts" | awk '{printf "    %-48s %5d\n", $2, $1}'
            else
                echo "    (none)"
            fi
            echo ""
        done <<< "$modules_list"
    } > "$output_file"
    
    echo "  Saved to: $output_file"
    echo ""
    echo "Overall resource type summary:"
    echo "$resource_counts" | awk '{printf "  %-50s %5d\n", $2, $1}' | head -10
}

# Main function
main() {
    parse_command_line "$@"
    
    echo "Terraform Resource Type Collection Script"
    echo "=========================================="
    echo "Repository path: $REPO_PATH"
    echo "Output directory: $OUTPUT_DIR"
    echo "Excluded directories: $EXCLUDE_DIRS"
    echo ""
    
    validate_repo_path
    
    echo "Starting resource type collection..."
    echo ""
    
    collect_resource_types
    
    echo ""
    echo "Resource type collection complete!"
    echo "Results saved to: $OUTPUT_DIR"
}

main "$@"

