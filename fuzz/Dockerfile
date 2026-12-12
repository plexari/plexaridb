# Dockerfile for oss-fuzz integration.
# See: https://google.github.io/oss-fuzz/getting-started/new-project-guide/
#
# This file would live at projects/plexaridb/Dockerfile in the oss-fuzz repo.
# It is kept here for reference and local testing.

FROM gcr.io/oss-fuzz-base/base-builder

RUN apt-get update && apt-get install -y make

COPY . $SRC/plexaridb
WORKDIR $SRC/plexaridb/fuzz

COPY fuzz/build.sh $SRC/build.sh
