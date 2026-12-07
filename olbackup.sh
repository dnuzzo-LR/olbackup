#!/bin/ksh
# On-line backup for home directories
# @(#)olbackup.sh	1.14

exec 3>&1 4>&2 >>"/home/backup/var/logs/`date '+%Y-%b'`-olbackup.log" 2>&1

if [ $# -gt 0 -a "clean" = "${1}" ] ; then

	# Remove Files that have not been modified in 200 days.
	find /export/home/ONLINE_BACKUP -type f -mtime +200 -exec rm -f {} \;

	# Remove Empty Directories
	find /export/home/ONLINE_BACKUP -type d -exec rmdir {} \; >/dev/null 2>&1

	cd /export/home/ONLINE_BACKUP

	#df -k . | cut -c20-140 | sed "s#^#`date '+%D %T'`:#"
	du -sh /export/home/ONLINE_BACKUP | sed "s#^#`date '+%D %T'`:  #"	
	echo "`date '+%D %T'`:All Cleaned Up"
	exit 0
fi

#GREP=/usr/xpg4/bin/grep
#R=/usr/local/bin/rsync

GREP=/usr/bin/grep
R=/bin/rsync

function makefilelist
{
	# Generate a list of files that have been updated in the
	# last 24 hours, and are less then 5 Meg. Make it look 
	# like relative path names with the sed command.
	# remove the check for file size (-size -5000000c) for now.

	find ${1} -follow -type f -mtime -1 -print 2>/dev/null \
		| $GREP -v \
		-e "\.[oa]$" \
		-e "\.class$" \
		-e "\.m[osl]$" \
		-e "~$" \
		-e "\.s[ol]$" \
		-e "/.#" \
		-e "/3b2/bin/" \
		-e "/snmp/obj/" \
		-e "/3b2/mpas_bin/" \
		-e "/gui/web/bin/" | sed "s#${1}#.#"
}

echo "`date '+%D %T'`:Start"

total=0

filelist=/tmp/rsynclist.${$}

. /home/backup/etc/olbackup.rc

before=$(find /export/home/ONLINE_BACKUP -type f | wc -l)

# for user in $users
# do
# 	if [ ! -d /home/$user/online_backup ] ; then
# 		continue
# 	fi
#
# 	source="/home/${user}/online_backup"
# 	target="/export/home/ONLINE_BACKUP/${user}"
#
# 	makefilelist ${source} > ${filelist}
#
# 	cnt=$(cat ${filelist} | wc -l)
# 	total=$((total + cnt))
#
# 	#printf "`date '+%D %T'`:%4d file(s) for [%7s]\n" $cnt $user
#
# 	$R -rqptgo --files-from=${filelist} ${source} ${target}/online_backup
#
# 	touch ${target} ${target}/online_backup
#
# 	# Remove the file list
# 	rm -f ${filelist}
# done

today=$(date '+%b-%d')

for user in $users
do
	if [ ! -d /home/$user/online_backup ] ; then
		continue
	fi

	source="/home/${user}/online_backup"
	target="/export/home/ONLINE_BACKUP/${user}"

	makefilelist ${source} > ${filelist}

	cnt=$(cat ${filelist} | wc -l)
	total=$((total + cnt))

	#printf "`date '+%D %T'`:%4d file(s) for [%7s]\n" $cnt $user

	mkdir -p "${target}/online_backup/${today}"

	$R -rqptgo --files-from=${filelist} ${source} ${target}/online_backup/${today}

	touch ${target} ${target}/online_backup/${today}

	# Remove the file list
	rm -f ${filelist}
done


after=$(find /export/home/ONLINE_BACKUP -type f | wc -l)
new=$((after - before))

printf "`date '+%D %T'`:%4d File(s) Backed Up. %d New File(s)\n" $total  $new
