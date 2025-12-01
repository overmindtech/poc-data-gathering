#!/usr/bin/env bash

# POC Data Collection Script
# Collects GitHub repository metrics for POC baseline analysis using GitHub CLI and GraphQL

set -o errexit
set -o nounset
set -o pipefail

# Default values
DEFAULT_MONTHS=12
DEFAULT_OUTPUT_DIR="./poc-data"

# Global variables
ORG=""
REPO=""
MONTHS="$DEFAULT_MONTHS"
OUTPUT_DIR="$DEFAULT_OUTPUT_DIR"

show_help() {
    cat << EOF
Usage: $(basename "$0") [OPTIONS]

Collect GitHub repository metrics for POC baseline analysis.

Required Options:
    --org ORGANIZATION     GitHub organization name
    --repo REPOSITORY      Repository name within the organization

Optional Options:
    --months NUMBER        Number of months to look back (default: $DEFAULT_MONTHS)
    --output-dir PATH      Base output directory (default: $DEFAULT_OUTPUT_DIR)
    -h, --help            Display this help message

Examples:
    $(basename "$0") --org myorg --repo myrepo
    $(basename "$0") --org myorg --repo myrepo --months 6 --output-dir ./data
EOF
}

parse_command_line() {
    while :; do
        case "${1:-}" in
            -h|--help)
                show_help
                exit 0
                ;;
            --org)
                if [[ -n "${2:-}" ]]; then
                    ORG="$2"
                    shift
                else
                    echo "ERROR: '--org' cannot be empty." >&2
                    show_help
                    exit 1
                fi
                ;;
            --repo)
                if [[ -n "${2:-}" ]]; then
                    REPO="$2"
                    shift
                else
                    echo "ERROR: '--repo' cannot be empty." >&2
                    show_help
                    exit 1
                fi
                ;;
            --months)
                if [[ -n "${2:-}" ]]; then
                    MONTHS="$2"
                    shift
                else
                    echo "ERROR: '--months' cannot be empty." >&2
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
    if [[ -z "$ORG" ]]; then
        echo "ERROR: '--org' is required." >&2
        show_help
        exit 1
    fi

    if [[ -z "$REPO" ]]; then
        echo "ERROR: '--repo' is required." >&2
        show_help
        exit 1
    fi

    # Validate months is a positive integer
    if ! [[ "$MONTHS" =~ ^[1-9][0-9]*$ ]]; then
        echo "ERROR: '--months' must be a positive integer." >&2
        show_help
        exit 1
    fi
}

# Check if gh CLI is installed and authenticated
check_gh_cli() {
    if ! command -v gh &> /dev/null; then
        echo "ERROR: GitHub CLI (gh) is not installed." >&2
        echo "Please install it from: https://cli.github.com/" >&2
        exit 1
    fi

    if ! gh auth status &> /dev/null; then
        echo "ERROR: GitHub CLI is not authenticated." >&2
        echo "Please run: gh auth login" >&2
        exit 1
    fi
}

# Check if repository is accessible
check_repo_access() {
    if ! gh repo view "$ORG/$REPO" &> /dev/null; then
        echo "ERROR: Cannot access repository $ORG/$REPO" >&2
        echo "Please ensure you have access to this repository." >&2
        exit 1
    fi
}

# Calculate date N months ago in ISO 8601 format
calculate_date_months_ago() {
    local months=$1
    if [[ "$(uname)" == "Darwin" ]]; then
        # macOS
        date -u -v-${months}m +"%Y-%m-%dT%H:%M:%SZ" 2>/dev/null || date -u -j -v-${months}m +"%Y-%m-%dT%H:%M:%SZ"
    else
        # Linux
        date -u -d "${months} months ago" +"%Y-%m-%dT%H:%M:%SZ"
    fi
}

# Collect contributors data
collect_contributors() {
    echo "Collecting contributors data..."

    local output_file="$OUTPUT_DIR/contributors/${ORG}-${REPO}-contributors.json"
    mkdir -p "$(dirname "$output_file")"

    # Get contributors using REST API (more reliable than GraphQL for this)
    local start_time
    start_time=$(date +%s)

    local contributors_json
    contributors_json=$(gh api "repos/$ORG/$REPO/contributors" --paginate 2>/dev/null || echo "[]")

    local end_time
    end_time=$(date +%s)
    local duration=$((end_time - start_time))

    # Process and structure the data
    local metadata
    metadata=$(cat << EOF
{
  "metadata": {
    "collection_timestamp": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
    "parameters": {
      "org": "$ORG",
      "repo": "$REPO",
      "months": $MONTHS
    },
    "query_execution_time_seconds": $duration
  },
  "contributors": $contributors_json
}
EOF
)

    echo "$metadata" | jq '.' > "$output_file"
    echo "  Saved to: $output_file"
}

# Collect pull requests data
collect_pull_requests() {
    echo "Collecting pull requests data..."

    local output_file="$OUTPUT_DIR/prs/${ORG}-${REPO}-prs.json"
    mkdir -p "$(dirname "$output_file")"

    local since_date
    since_date=$(calculate_date_months_ago "$MONTHS")

    echo "  Looking back to: $since_date"

    local query_template
    query_template=$(cat << 'QUERY_EOF'
query($owner: String!, $repo: String!, $cursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequests(
      first: 100
      after: $cursor
      states: [OPEN, CLOSED, MERGED]
      orderBy: {field: CREATED_AT, direction: DESC}
    ) {
      pageInfo {
        hasNextPage
        endCursor
      }
      nodes {
        number
        title
        state
        createdAt
        mergedAt
        closedAt
        author {
          login
        }
        reviews(first: 100) {
          totalCount
          nodes {
            author {
              login
            }
            state
            submittedAt
          }
        }
      }
    }
  }
}
QUERY_EOF
)

    local start_time
    start_time=$(date +%s)

    # Collect all PRs with pagination
    local all_prs="[]"
    local cursor="null"
    local has_next_page=true
    local page_count=0

    while [[ "$has_next_page" == "true" ]]; do
        page_count=$((page_count + 1))
        echo "  Fetching PRs page $page_count..."

        local temp_response
        temp_response=$(mktemp)

        # Build variables JSON
        local variables_json
        if [[ "$cursor" == "null" ]]; then
            variables_json=$(jq -c -n \
                --arg owner "$ORG" \
                --arg repo "$REPO" \
                '{owner: $owner, repo: $repo, cursor: null}')
        else
            variables_json=$(jq -c -n \
                --arg owner "$ORG" \
                --arg repo "$REPO" \
                --arg cursor "$cursor" \
                '{owner: $owner, repo: $repo, cursor: $cursor}')
        fi

        # Build full GraphQL request body
        local request_body
        request_body=$(jq -c -n \
            --arg query "$query_template" \
            --argjson variables "$variables_json" \
            '{query: $query, variables: $variables}')

        # Execute GraphQL query via stdin
        if ! echo "$request_body" | gh api graphql --input - > "$temp_response" 2>&1; then
            if grep -q "rate limit\|RATE_LIMITED" "$temp_response"; then
                echo "  Rate limit detected. Waiting 60 seconds..."
                sleep 60
                rm -f "$temp_response"
                continue
            else
                echo "ERROR: GraphQL query failed." >&2
                cat "$temp_response" >&2
                rm -f "$temp_response"
                exit 1
            fi
        fi

        # Check for errors in response
        local errors
        errors=$(jq -r '.errors // empty' "$temp_response" 2>/dev/null)
        if [[ -n "$errors" ]] && [[ "$errors" != "null" ]] && [[ "$errors" != "[]" ]]; then
            echo "ERROR: GraphQL query returned errors:" >&2
            echo "$errors" | jq '.' >&2
            rm -f "$temp_response"
            exit 1
        fi

        # Extract PRs from this page and filter by date
        local page_prs
        page_prs=$(jq -r --arg since_date "$since_date" '
          .data.repository.pullRequests.nodes[] |
          select(.createdAt >= $since_date)
        ' "$temp_response" 2>/dev/null || echo "[]")

        # Merge PRs
        if [[ -n "$page_prs" ]] && [[ "$page_prs" != "[]" ]]; then
            local prs_array
            prs_array=$(echo "$page_prs" | jq -s '.')
            if [[ "$all_prs" == "[]" ]]; then
                all_prs="$prs_array"
            else
                all_prs=$(echo "$all_prs $prs_array" | jq -s 'add')
            fi
        fi

        # Check pagination
        local next_cursor
        local has_next
        next_cursor=$(jq -r '.data.repository.pullRequests.pageInfo.endCursor // "null"' "$temp_response" 2>/dev/null || echo "null")
        has_next=$(jq -r '.data.repository.pullRequests.pageInfo.hasNextPage // false' "$temp_response" 2>/dev/null || echo "false")

        # Check if we've gone past our date range (stop early if oldest PR is before our date range)
        local oldest_pr_date
        oldest_pr_date=$(jq -r '.data.repository.pullRequests.nodes[-1].createdAt // ""' "$temp_response" 2>/dev/null || echo "")

        if [[ "$has_next" == "true" && "$next_cursor" != "null" && -n "$next_cursor" ]]; then
            if [[ -n "$oldest_pr_date" ]] && [[ "$oldest_pr_date" < "$since_date" ]]; then
                # We've fetched all PRs in our date range
                echo "  Reached date boundary, stopping pagination."
                has_next_page=false
            else
                cursor="$next_cursor"
                sleep 1
            fi
        else
            has_next_page=false
        fi

        rm -f "$temp_response"
    done

    local end_time
    end_time=$(date +%s)
    local duration=$((end_time - start_time))

    # Process PRs to calculate metrics
    local processed_prs
    processed_prs=$(echo "$all_prs" | jq --arg since_date "$since_date" '
      map(select(.createdAt >= $since_date)) |
      map({
        number: .number,
        title: .title,
        state: .state,
        createdAt: .createdAt,
        mergedAt: .mergedAt,
        closedAt: .closedAt,
        author: .author.login,
        reviewCount: .reviews.totalCount,
        reviews: .reviews.nodes | map({
          author: .author.login,
          state: .state,
          submittedAt: .submittedAt
        }),
        firstReviewAt: (
          .reviews.nodes |
          map(select(.submittedAt != null)) |
          sort_by(.submittedAt) |
          .[0].submittedAt // null
        )
      }) |
      map(. + {
        waitTimeSeconds: (
          if .firstReviewAt and .createdAt then
            ((.firstReviewAt | fromdateiso8601) - (.createdAt | fromdateiso8601))
          else null end
        ),
        reviewTimeSeconds: (
          if .mergedAt and .firstReviewAt then
            ((.mergedAt | fromdateiso8601) - (.firstReviewAt | fromdateiso8601))
          else null end
        ),
        reviewerCount: ([.reviews[].author] | unique | length)
      })
    ')

    # Create output with metadata
    local output
    output=$(cat << EOF
{
  "metadata": {
    "collection_timestamp": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
    "parameters": {
      "org": "$ORG",
      "repo": "$REPO",
      "months": $MONTHS,
      "since_date": "$since_date"
    },
    "query_execution_time_seconds": $duration,
    "total_prs": $(echo "$processed_prs" | jq 'length')
  },
  "pull_requests": $processed_prs
}
EOF
)

    echo "$output" | jq '.' > "$output_file"
    echo "  Saved to: $output_file"
    echo "  Total PRs collected: $(echo "$processed_prs" | jq 'length')"
}

# Collect review data and calculate metrics
collect_reviews() {
    echo "Collecting review data..."

    # This data is already collected in collect_pull_requests, but we'll create a dedicated review analysis
    local prs_file="$OUTPUT_DIR/prs/${ORG}-${REPO}-prs.json"
    local output_file="$OUTPUT_DIR/reviews/${ORG}-${REPO}-reviews.json"

    if [[ ! -f "$prs_file" ]]; then
        echo "ERROR: PRs file not found. Run PR collection first." >&2
        exit 1
    fi

    mkdir -p "$(dirname "$output_file")"

    local start_time
    start_time=$(date +%s)

    # Extract and analyze review data
    local review_analysis
    review_analysis=$(jq -r '.pull_requests' "$prs_file" | jq '
      {
        reviews: [.[] | .reviews[]] | flatten,
        reviewerStats: (
          [.[] | .reviews[]] | flatten |
          group_by(.author) |
          map({
            reviewer: .[0].author,
            totalReviews: length,
            approved: [.[] | select(.state == "APPROVED")] | length,
            changesRequested: [.[] | select(.state == "CHANGES_REQUESTED")] | length,
            commented: [.[] | select(.state == "COMMENTED")] | length
          }) |
          sort_by(-.totalReviews)
        ),
        prReviewMetrics: [.[] | {
          prNumber: .number,
          reviewers: [.reviews[].author] | unique,
          reviewerCount: ([.reviews[].author] | unique | length),
          waitTimeSeconds: .waitTimeSeconds,
          reviewTimeSeconds: .reviewTimeSeconds
        }]
      }
    ')

    local end_time
    end_time=$(date +%s)
    local duration=$((end_time - start_time))

    local metadata
    metadata=$(jq -r '.metadata' "$prs_file")

    local output
    output=$(cat << EOF
{
  "metadata": $metadata,
  "analysis_timestamp": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "analysis_duration_seconds": $duration,
  "review_analysis": $review_analysis
}
EOF
)

    echo "$output" | jq '.' > "$output_file"
    echo "  Saved to: $output_file"
}

# Collect historical trends
collect_trends() {
    echo "Collecting historical trends..."

    local prs_file="$OUTPUT_DIR/prs/${ORG}-${REPO}-prs.json"
    local output_file="$OUTPUT_DIR/trends/${ORG}-${REPO}-trends.json"

    if [[ ! -f "$prs_file" ]]; then
        echo "ERROR: PRs file not found. Run PR collection first." >&2
        exit 1
    fi

    mkdir -p "$(dirname "$output_file")"

    local start_time
    start_time=$(date +%s)

    # Calculate trends
    local trends
    trends=$(jq -r '.pull_requests' "$prs_file" | jq '
      {
        monthlyVolume: (
          group_by(.createdAt[:7]) | # Group by YYYY-MM
          map({
            month: .[0].createdAt[:7],
            count: length,
            merged: [.[] | select(.state == "MERGED")] | length,
            closed: [.[] | select(.state == "CLOSED")] | length,
            open: [.[] | select(.state == "OPEN")] | length
          }) |
          sort_by(.month)
        ),
        waitTimeStats: {
          median: ([.[] | .waitTimeSeconds] | map(select(. != null)) | sort | if length > 0 then .[length/2] else null end),
          p95: ([.[] | .waitTimeSeconds] | map(select(. != null)) | sort | if length > 0 then .[(length * 95 / 100)] else null end),
          mean: ([.[] | .waitTimeSeconds] | map(select(. != null)) | if length > 0 then add / length else null end),
          min: ([.[] | .waitTimeSeconds] | map(select(. != null)) | if length > 0 then min else null end),
          max: ([.[] | .waitTimeSeconds] | map(select(. != null)) | if length > 0 then max else null end)
        },
        reviewTimeStats: {
          median: ([.[] | .reviewTimeSeconds] | map(select(. != null)) | sort | if length > 0 then .[length/2] else null end),
          p95: ([.[] | .reviewTimeSeconds] | map(select(. != null)) | sort | if length > 0 then .[(length * 95 / 100)] else null end),
          mean: ([.[] | .reviewTimeSeconds] | map(select(. != null)) | if length > 0 then add / length else null end),
          min: ([.[] | .reviewTimeSeconds] | map(select(. != null)) | if length > 0 then min else null end),
          max: ([.[] | .reviewTimeSeconds] | map(select(. != null)) | if length > 0 then max else null end)
        },
        topReviewers: (
          [.[] | .reviews[].author] | flatten |
          group_by(.) |
          map({
            reviewer: .[0],
            reviewCount: length
          }) |
          sort_by(-.reviewCount) |
          .[:10] # Top 10
        ),
        reviewerConcentration: (
          (([.[] | .reviews] | flatten | length) as $total |
          ([.[] | .reviews[].author] | flatten | unique | length) as $unique |
          ([.[] | .reviews[].author] | flatten | group_by(.) | map({reviewer: .[0], count: length}) | sort_by(-.count) | .[:3] | map(.count) | add) as $top3Count |
          {
            totalReviews: $total,
            uniqueReviewers: $unique,
            top3ReviewerShare: (if $total > 0 then ($top3Count / $total * 100) else 0 end)
          })
        )
      }
    ')

    local end_time
    end_time=$(date +%s)
    local duration=$((end_time - start_time))

    local metadata
    metadata=$(jq -r '.metadata' "$prs_file")

    local output
    output=$(cat << EOF
{
  "metadata": $metadata,
  "analysis_timestamp": "$(date -u +"%Y-%m-%dT%H:%M:%SZ")",
  "analysis_duration_seconds": $duration,
  "trends": $trends
}
EOF
)

    echo "$output" | jq '.' > "$output_file"
    echo "  Saved to: $output_file"
}

# Main function
main() {
    parse_command_line "$@"

    echo "POC Data Collection Script"
    echo "=========================="
    echo "Organization: $ORG"
    echo "Repository: $REPO"
    echo "Time range: Last $MONTHS months"
    echo "Output directory: $OUTPUT_DIR"
    echo ""

    check_gh_cli
    check_repo_access

    echo "Starting data collection..."
    echo ""

    # Collect all data
    collect_contributors
    echo ""

    collect_pull_requests
    echo ""

    collect_reviews
    echo ""

    collect_trends
    echo ""

    echo "Data collection complete!"
    echo "Results saved to: $OUTPUT_DIR"
}

main "$@"

