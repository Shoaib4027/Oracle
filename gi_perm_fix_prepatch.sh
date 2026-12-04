#!/bin/bash
# =============================================================================
# gi_perm_fix_prepatch.sh
# Fix CVU "stage -pre patch" failures PRVH-0111 / PRVH-0113 on the Grid home
# before applying GI RU 23.26.4 (patch 40002013).
#
# Source: patching_pre.txt (cluvfy output, nodes eissiuatdb01/02/03)
#
# RUN AS : root   (bin/oklist, okinit, okdstry are owned by root:oinstall,
#                  grid cannot chmod them)
# WHERE  : on EACH node, one node at a time (db01 -> db02 -> db03)
# IMPACT : only adds "others" read/execute on 6 files. No chown, no relink,
#          no restart. CRS / ASM / DB can stay up.
# =============================================================================

GH=/u01/app/23.0.0/grid
NODE=$(hostname -s)
FILES="$GH/bin/oklist $GH/bin/okinit $GH/bin/okdstry \
$GH/lib/libocci.so.23.1 $GH/lib/libasmperl.so $GH/lib/ldflags"

[ "$(id -u)" -ne 0 ] && { echo "ERROR: run as root"; exit 1; }

# -----------------------------------------------------------------------------
# 1. Save current state (for rollback / audit)
# -----------------------------------------------------------------------------
ls -l $FILES                               > /root/gi_perms_before_${NODE}.txt
stat -c '%a %n' $FILES                     > /root/gi_perms_before_${NODE}.mode   # used by gi_perm_revert_prepatch.sh
find $GH -perm /6000 -type f | sort        > /root/suid_before_${NODE}.txt
echo "### BEFORE"; cat /root/gi_perms_before_${NODE}.txt

# -----------------------------------------------------------------------------
# 2. Fix permissions (exactly what CVU reported)
#    PRVH-0111 = needs read for others, PRVH-0113 = needs execute for others
# -----------------------------------------------------------------------------
chmod o+rx $GH/bin/oklist                  # 750 -> 755  (0111 + 0113)
chmod o+rx $GH/bin/okinit                  # 750 -> 755  (0111 + 0113)
chmod o+rx $GH/bin/okdstry                 # 750 -> 755  (0111 + 0113)
chmod o+rx $GH/lib/libocci.so.23.1         # 750 -> 755  (0111 + 0113)
chmod o+r  $GH/lib/libasmperl.so           # 750 -> 754  (0111 only)
chmod o+r  $GH/lib/ldflags                 # 640 -> 644  (0111 only)

# -----------------------------------------------------------------------------
# 3. Verify
# -----------------------------------------------------------------------------
echo "### AFTER"; ls -l $FILES

find $GH -perm /6000 -type f | sort        > /root/suid_after_${NODE}.txt
if diff /root/suid_before_${NODE}.txt /root/suid_after_${NODE}.txt >/dev/null; then
  echo "OK: setuid/setgid files unchanged"
else
  echo "WARNING: setuid/setgid list changed - investigate before patching"
fi

$GH/bin/crsctl check cluster -all

# -----------------------------------------------------------------------------
# 4. Next (as grid user):   cluvfy stage -pre patch
#    "Software home ...PASSED" expected on all nodes.
# -----------------------------------------------------------------------------

# -----------------------------------------------------------------------------
# ROLLBACK (as root) - only if ever needed: run gi_perm_revert_prepatch.sh
# or manually restore the original permissions:
#   chmod 750 $GH/bin/oklist $GH/bin/okinit $GH/bin/okdstry \
#             $GH/lib/libocci.so.23.1 $GH/lib/libasmperl.so
#   chmod 640 $GH/lib/ldflags
# -----------------------------------------------------------------------------
