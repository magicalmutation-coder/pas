# PowerAgent - the application package

This folder is the application itself, mirrored here from the source repository so a
machine can install and update it from the store without cloning the source.

- poweragent-latest.zip - the current package
- elease.json - version, commit, sha256 and what was deliberately withheld
- history\ - the last 5 packages, for going back

## Install

    Expand-Archive .\poweragent-latest.zip -DestinationPath C:\apps\poweragent
    cd C:\apps\poweragent
    .\install.cmd          # checks and installs what is missing
    .\start-agent.cmd      # runs it and opens the dashboard

## Update

Verify the download against elease.json first, then unpack over the programme
files. Your own files are not in the package: ollamamon.settings.json, data\,
jobs\, workspace\, 
otes\ and both bridge sessions stay where they are.

The package contains no secrets. What it does **not** contain is as deliberate as
what it does: anything listed in elease.json -> withhold was left out.