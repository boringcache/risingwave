#!/usr/bin/env bash
set -euo pipefail

prepare_dockerfile() {
    awk '
        /^RUN \.\/build-debezium\.sh && / {
            matches++
            print "RUN --mount=type=bind,from=debezium-seed,target=/debezium-seed \\"
            print "  rm -f debezium/.git && git init -q debezium && \\"
            print "  if [ -f /debezium-seed/debezium-maven.tar.gz ]; then \\"
            print "    mkdir -p /root/.m2/repository && \\"
            print "    tar -xzf /debezium-seed/debezium-maven.tar.gz -C /root/.m2/repository; \\"
            print "  fi && \\"
            sub(/^RUN /, "  ")
        }
        { print }
        END { if (matches != 1) exit 1 }
    ' docker/Dockerfile

    cat <<'DOCKERFILE'

FROM scratch AS connector-proof
COPY --from=java-builder /risingwave/bin/connector-node/ /connector-node/
DOCKERFILE
}

case "${1:-}" in
    produce)
        version="$(sed -n 's/^BUILD_ENV_VERSION=//p' ci/.env)"
        : "${version:?RisingWave CI image version is missing}"
        image="public.ecr.aws/w1p7b4n3/rw-build-env:${version}"

        docker pull "$image"
        mkdir "$RUNNER_TEMP/debezium-maven"
        SECONDS=0
        docker run --rm \
            --mount "type=bind,source=$PWD,target=/risingwave" \
            --mount "type=bind,source=$RUNNER_TEMP/debezium-maven,target=/maven" \
            --workdir /risingwave "$image" \
            bash -ec 'java -version; mvn -version; java/build-debezium.sh -Dmaven.repo.local=/maven'
        build_seconds=$SECONDS

        SECONDS=0
        test -s "$RUNNER_TEMP/debezium-maven/io/debezium/.risingwave-fork-stamp"
        tar -C "$RUNNER_TEMP/debezium-maven" -czf "$RUNNER_TEMP/debezium-maven.tar.gz" io/debezium
        archive_bytes="$(wc -c < "$RUNNER_TEMP/debezium-maven.tar.gz" | tr -d ' ')"
        {
            echo "Debezium build in RisingWave's CI image took ${build_seconds}s."
            echo "Packaging took ${SECONDS}s and produced ${archive_bytes} bytes."
        } | tee -a "$GITHUB_STEP_SUMMARY"
        ;;
    dockerfile)
        prepare_dockerfile
        ;;
    docker)
        mode="${2:?Specify control or restore}"
        seed="$RUNNER_TEMP/debezium-seed"
        mkdir "$seed"
        case "$mode" in
            control) ;;
            restore)
                mv "$RUNNER_TEMP/debezium-maven.tar.gz" "$seed/"
                ;;
            *) exit 2 ;;
        esac

        prepare_dockerfile > "$RUNNER_TEMP/Dockerfile.connector"
        log="$RUNNER_TEMP/connector-build.log"
        output="$RUNNER_TEMP/connector-output"

        lscpu | awk -F: '/^(Architecture|CPU\(s\)|Model name):/ {print}'
        SECONDS=0
        docker buildx build \
            --file "$RUNNER_TEMP/Dockerfile.connector" \
            --build-context "debezium-seed=$seed" \
            --platform linux/amd64 --target connector-proof --progress plain \
            --output "type=local,dest=$output" . 2>&1 | tee "$log"
        build_seconds=$SECONDS
        test -n "$(find "$output/connector-node" -type f -name '*debezium-connector-postgres*.jar' -print -quit)"

        if [[ "$mode" == restore ]]; then
            grep -qE '^#[0-9]+ [0-9.]+ Debezium fork .* skipping its build' "$log"
        elif grep -qE '^#[0-9]+ [0-9.]+ Debezium fork .* skipping its build' "$log"; then
            echo 'The cold control unexpectedly reused an existing Debezium build.' >&2
            exit 1
        fi

        echo "Docker Java stage ($mode) built and exported connector files in ${build_seconds}s." | tee -a "$GITHUB_STEP_SUMMARY"
        ;;
    *)
        echo 'Usage: debezium.sh {produce|dockerfile|docker {control|restore}}' >&2
        exit 2
        ;;
esac
