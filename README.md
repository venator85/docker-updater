# docker-updater

This script operates on the running Docker Compose stacks specified in the configuration file, pulling the latest updates for their container images. Stacks without running containers are skipped. If any updates are found, it **restarts the entire Docker Compose stack** to apply the changes. The obsolete images are pruned automatically.

It also sends an email report when images are updated or an operation fails. Reports show the check for each image, a single line for each update, details of failed operations, and the total space reclaimed by pruning. The subject starts with ✅ if the run completes successfully or ‼️ if any operation fails after exhausting its retries.

## Registry rate limits

When a registry returns `toomanyrequests` or HTTP 429, the script retries the affected image up to four times with exponential backoff (at least 60, 120, 240 and 480 seconds, plus random jitter). A longer `Retry-After` delay reported by the registry is respected. Other pull failures are retried up to twice.

For Docker Hub pull quotas, run `docker login` as the user that runs the script and [check the Docker Hub pull limits](https://docs.docker.com/docker-hub/usage/pulls/). LinuxServer.io's `lscr.io` currently redirects requests to GitHub Container Registry. If the redirect service is the source of the problem, you can use `ghcr.io/linuxserver/<image>:<tag>` directly in your Compose file. See the [LinuxServer.io FAQ](https://docs.linuxserver.io/faq/#what-is-lscrio) and the [GitHub Container Registry authentication instructions](https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry#authenticating-to-the-container-registry).

## Prerequisites

- Docker and Docker Compose installed on your system
- A working mail service for email notifications and, on Debian-based systems, the `mailutils` package installed

## Installation

1. Clone or download the script

1. Create the required configuration files, see "Configuration" below

1. Add a cron job to run the script automatically for example:
```sh
0 9 * * * /home/user/docker-updater/docker-updater.sh
```

## Configuration

The script uses the following configuration files:

### `$HOME/.config/docker-updater/projects.conf` **(required)**

This file contains either the absolute path of the directories containing the `docker-compose.yml` files, or the absolute paths of the `docker-compose.yml` files themselves, one per line.

Lines starting with `#` and empty lines are ignored.

### `$HOME/.config/docker-updater/mail.conf` **(required)**

This file contains a single email address to which email notifications will be sent.

Lines starting with `#` and empty lines are ignored.

### `$HOME/.config/docker-updater/always_send_report` **(optional)**

If present, the mail report is always sent, even if there were no updates. The content of the file is ignored.


## License

This project is licensed under the MIT License.
