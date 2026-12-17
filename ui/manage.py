"""Administration commands, run in the ui container:

    docker compose exec ui python manage.py set-password [--user NAME] [--stdin]
        New administrator password (forgotten password, or account set without the browser).
        Asked twice on the terminal; --stdin reads it from the standard input (scripts).
    docker compose exec -T ui python manage.py hash-password --stdin < password.txt
        Prints the hash to put in UI_PASSWORD_HASH (or in the file of UI_PASSWORD_FILE) for an unattended install.
"""
import argparse
import getpass
import re
import sys

import settings_store


def read_password(from_stdin: bool) -> str:
    if from_stdin:
        return sys.stdin.readline().rstrip("\r\n")
    first = getpass.getpass("New password (10 characters at least): ")
    if getpass.getpass("Confirm the password: ") != first:
        sys.exit("The two passwords differ.")
    return first


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(prog="manage.py", description="Mosaic administration")
    sub = parser.add_subparsers(dest="command", required=True)
    sp = sub.add_parser("set-password", help="set the administrator password (written hashed to .env)")
    sp.add_argument("--user", help="user name (default: the current one)")
    sp.add_argument("--stdin", action="store_true", help="read the password from the standard input")
    hp = sub.add_parser("hash-password", help="print the hash of a password, for UI_PASSWORD_HASH")
    hp.add_argument("--stdin", action="store_true", help="read the password from the standard input")
    args = parser.parse_args(argv)

    password = read_password(args.stdin)
    if len(password) < 10:
        sys.exit("The password needs 10 characters at least.")
    if args.command == "hash-password":
        print(settings_store.hash_password(password))
        return 0
    user = (args.user or settings_store.username()).strip()
    if not re.fullmatch(r"[A-Za-z0-9._@-]{1,40}", user):
        sys.exit("User name: letters, digits and . _ @ - only.")
    settings_store.set_admin(user, password)
    print(f"Password of {user} saved in {settings_store.env_file()} (hashed). Your browser asks for it at the next page.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
