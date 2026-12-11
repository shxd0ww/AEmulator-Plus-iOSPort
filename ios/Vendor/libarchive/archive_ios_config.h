/* Hand-written libarchive configuration for iOS and the simulator.
   Only the formats the app needs are enabled: RAR (v4/RAR3 and RAR5), plus the
   filters that need no external codec. zlib and bzip2 come from the SDK. */
#ifndef ARCHIVE_IOS_CONFIG_H_INCLUDED
#define ARCHIVE_IOS_CONFIG_H_INCLUDED

#define __LIBARCHIVE_CONFIG_H_INCLUDED 1

#define HAVE_SYS_TYPES_H 1
#define HAVE_SYS_STAT_H 1
#define HAVE_SYS_TIME_H 1
#define HAVE_SYS_UTSNAME_H 1
#define HAVE_SYS_IOCTL_H 1
#define HAVE_SYS_WAIT_H 1
#define HAVE_SYS_PARAM_H 1
#define HAVE_SYS_MOUNT_H 1
#define HAVE_ERRNO_H 1
#define HAVE_FCNTL_H 1
#define HAVE_LIMITS_H 1
#define HAVE_STDLIB_H 1
#define HAVE_STRING_H 1
#define HAVE_STRINGS_H 1
#define HAVE_UNISTD_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_STDINT_H 1
#define HAVE_SIGNAL_H 1
#define HAVE_TIME_H 1
#define HAVE_DIRENT_H 1
#define HAVE_CTYPE_H 1
#define HAVE_LOCALE_H 1
#define HAVE_WCHAR_H 1
#define HAVE_PWD_H 1
#define HAVE_GRP_H 1
#define HAVE_UTIME_H 1
#define HAVE_ZLIB_H 1
#define HAVE_BZLIB_H 1
#define HAVE_LIBZ 1
#define HAVE_LIBBZ2 1

#define HAVE_MEMCMP 1
#define HAVE_MEMCPY 1
#define HAVE_MEMMOVE 1
#define HAVE_MEMSET 1
#define HAVE_STRCHR 1
#define HAVE_STRDUP 1
#define HAVE_STRERROR 1
#define HAVE_STRFTIME 1
#define HAVE_STRLEN 1
#define HAVE_STRNCMP 1
#define HAVE_STRRCHR 1
#define HAVE_STRTOL 1
#define HAVE_STRTOLL 1
#define HAVE_STRTOIMAX 1
#define HAVE_STRTOUMAX 1
#define HAVE_STRTOUMAX 1
#define HAVE_MKSTEMP 1
#define HAVE_FCHMOD 1
#define HAVE_FCHOWN 1
#define HAVE_FUTIMES 1
#define HAVE_GETEUID 1
#define HAVE_GETPID 1
#define HAVE_GETPWUID_R 1
#define HAVE_GETGRGID_R 1
#define HAVE_LOCALTIME_R 1
#define HAVE_GMTIME_R 1
#define HAVE_READLINK 1
#define HAVE_SYMLINK 1
#define HAVE_LCHOWN 1
#define HAVE_LINK 1
#define HAVE_LSTAT 1
#define HAVE_FSTAT 1
#define HAVE_STAT 1
#define HAVE_UTIMES 1
#define HAVE_VFORK 1
#define HAVE_FORK 1
#define HAVE_PIPE 1
#define HAVE_FCNTL 1
#define HAVE_POSIX_SPAWNP 1
#define HAVE_WAITPID 1
#define HAVE_SETLOCALE 1

#define HAVE_STRUCT_STAT_ST_MTIMESPEC_TV_NSEC 1
#define HAVE_STRUCT_TM_TM_GMTOFF 1
#define HAVE_STRUCT_TM_TM_ZONE 1
#define HAVE_STRUCT_STAT_ST_FLAGS 1
#define HAVE_STRUCT_STAT_ST_BLKSIZE 1
#define HAVE_STRUCT_STAT_ST_RDEV 1

#define HAVE_UNISTD_H 1
#define HAVE_INTTYPES_H 1
#define HAVE_SYS_TYPES_H 1

#define HAVE_DECL_STRERROR_R 1
#define HAVE_DECL_STRERROR_S 0

#define HAVE_FCHDIR 1
#define HAVE_WCSCPY 1
#define HAVE_WCSLEN 1
#define HAVE_WCSNCPY 1
#define HAVE_ARC4RANDOM_BUF 1
#define HAVE_TIMEGM 1
#define HAVE_GETLINE 1
#define HAVE_STRNLEN 1
#define HAVE_STRNDUP 1
#define HAVE_STRSEP 1

#define SIZEOF_WCHAR_T 4
#define SIZEOF_SHORT 2
#define SIZEOF_INT 4
#define SIZEOF_LONG 8
#define SIZEOF_LONG_LONG 8
#define SIZEOF_UNSIGNED 4
#define SIZEOF_UNSIGNED_LONG 8
#define SIZEOF_UNSIGNED_LONG_LONG 8
#define SIZEOF_VOID_P 8
#define SIZEOF_OFF_T 8
#define SIZEOF_TIME_T 8

#define ARCHIVE_ACL_SUPPORT 0
#define ARCHIVE_XATTR_SUPPORT 0

#ifndef __APPLE__
/* The Linux build only exists to smoke-test the vendored sources. */
#undef HAVE_SYS_MOUNT_H
#undef HAVE_STRUCT_STAT_ST_FLAGS
#undef HAVE_STRUCT_STAT_ST_MTIMESPEC_TV_NSEC
#define HAVE_STRUCT_STAT_ST_MTIM_TV_NSEC 1
#endif

#endif
