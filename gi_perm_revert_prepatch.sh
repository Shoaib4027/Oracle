#!/bin/bash
# =============================================================================
# gi_perm_revert_prepatch.sh
# Revert the permission change made by gi_perm_fix_prepatch.sh
# (restores the original hardened permissions on 6 Grid home files).
#
# RUN AS : root
# WHERE  : on EACH node where the fix was run
# WHEN   : NOT while opatchauto is running. Before patching, or after
#          patching is fully complete (if security team requires it).
# NOTE   : if you revert, the next GI patch will fail CVU PRVH-0111/0113 again.
# =============================================================================

GH=/u01/app/23.0.0/grid
NODE=$(hostname -s)
MODEFILE=/root/gi_perms_before_${NODE}.mode
FILES="$GH/bin/oklist $GH/bin/okinit $GH/bin/okdstry \
$GH/lib/libocci.so.23.1 $GH/lib/libasmperl.so $GH/lib/ldflags"

[ "$(id -u)" -ne 0 ] && { echo "ERROR: run as root"; exit 1; }

if pgrep -f opatchauto >/dev/null; then
  echo "ERROR: opatchauto is running - do not revert now"; exit 1
fi

echo "### BEFORE REVERT"; ls -l $FILES
find $GH -perm /6000 -type f | sort > /root/suid_before_revert_${NODE}.txt

# -----------------------------------------------------------------------------
# Option A (preferred): restore exact original modes saved by the fix script
# -----------------------------------------------------------------------------
if [ -s "$MODEFILE" ]; then
  echo "Restoring from $MODEFILE"
  while read -r mode file; do
    [ -e "$file" ] && chmod "$mode" "$file" && echo "chmod $mode $file"
  done < "$MODEFILE"

# -----------------------------------------------------------------------------
# Option B (fallback): original values seen in patching_pre.txt
# -----------------------------------------------------------------------------
else
  echo "$MODEFILE not found - using known original values (750/640)"
  chmod 750 $GH/bin/oklist                 # 755 -> 750
  chmod 750 $GH/bin/okinit                 # 755 -> 750
  chmod 750 $GH/bin/okdstry                # 755 -> 750
  chmod 750 $GH/lib/libocci.so.23.1        # 755 -> 750
  chmod 750 $GH/lib/libasmperl.so          # 754 -> 750
  chmod 640 $GH/lib/ldflags                # 644 -> 640
fi

# -----------------------------------------------------------------------------
# Verify
# -----------------------------------------------------------------------------
echo "### AFTER REVERT"; ls -l $FILES

find $GH -perm /6000 -type f | sort > /root/suid_after_revert_${NODE}.txt
if diff /root/suid_before_revert_${NODE}.txt /root/suid_after_revert_${NODE}.txt >/dev/null; then
  echo "OK: setuid/setgid files unchanged"
else
  echo "WARNING: setuid/setgid list changed - investigate"
fi

$GH/bin/crsctl check cluster -all
