#!/bin/sh
# Old and new password on stdin: the disk follows the one changed in Settings. Whoever knows the old one may (polkit).
exec /usr/lib/vyntaris/disk-password change
