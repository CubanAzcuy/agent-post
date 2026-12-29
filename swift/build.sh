#!/bin/sh
# Builds the mailbox and puts it where `post` looks for it: live/post. Until this has been run, `post` uses the Python program.
set -e
cd "$(dirname "$0")"
swift build -c release
mkdir -p ../live
cp .build/release/post ../live/post.new
mv ../live/post.new ../live/post      # in one step: a session that starts `post` this moment gets the old one or the new one, never half
../live/post stats >/dev/null && echo "built: $(cd .. && pwd)/live/post"
