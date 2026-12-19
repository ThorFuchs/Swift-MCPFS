// SPDX-License-Identifier: Apache-2.0
#define _GNU_SOURCE
#include "CMCPFSMountBroker.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

// A test-only helper. No mount, no privileges, no replacement of the OS helper.
// A private marker gates the real child across a terminal/group signal.
static int child(const char *dir, int mount) {
    char ready[4096], release[4096];
    if (snprintf(ready,sizeof ready,"%s/ready",dir) >= (int)sizeof ready ||
        snprintf(release,sizeof release,"%s/release",dir) >= (int)sizeof release) return 2;
    int fd = open(ready,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC,0600);
    if (fd < 0) return 3;
    if (dprintf(fd,"%ld %ld\n",(long)getpid(),(long)getpgrp()) < 0 || close(fd)) return 4;
    struct timespec delay = {.tv_nsec=10000000};
    for (int i=0; i<500; i++) {
        if (access(release,F_OK)==0) {
            if (!mount) return 0;
            int sent=open("/dev/null",O_RDWR|O_CLOEXEC); if(sent<0) return 5;
            unsigned char byte=0;
            struct iovec iov={.iov_base=&byte,.iov_len=1};
            union {struct cmsghdr align; unsigned char data[CMSG_SPACE(sizeof(int))];} c;
            memset(&c,0,sizeof c);
            struct msghdr msg={.msg_iov=&iov,.msg_iovlen=1,.msg_control=c.data,.msg_controllen=sizeof c.data};
            struct cmsghdr *header=CMSG_FIRSTHDR(&msg);
            header->cmsg_level=SOL_SOCKET; header->cmsg_type=SCM_RIGHTS; header->cmsg_len=CMSG_LEN(sizeof(int));
            memcpy(CMSG_DATA(header),&sent,sizeof sent);
            ssize_t n=sendmsg(3,&msg,MSG_NOSIGNAL); close(sent); return n==1?0:6;
        }
        nanosleep(&delay,NULL);
    }
    return 7;
}
int main(int argc,char **argv) {
    if(argc==5 && !strcmp(argv[1],"-o")) return child(argv[4],1);
    if(argc==4 && !strcmp(argv[1],"-u")) return child(argv[3],0);
    if(argc!=4 || strcmp(argv[1],"parent")) return 2;
    int mount=!strcmp(argv[2],"mount");
    if(!mount && strcmp(argv[2],"unmount")) return 2;
    char *self=realpath(argv[0],NULL); if(!self) return 2;
    if(mcpfs_install_stop_signals()) { free(self); return 2; }
    int fd=-1,joined=0;
    printf("PARENT_READY pid=%ld pgid=%ld\n",(long)getpid(),(long)getpgrp()); fflush(stdout);
    int status=mcpfs_run_helper(self,argv[3],mount?"fixed":NULL,7000,&fd,&joined);
    int stopped=mcpfs_stop_requested(), valid=mount ? fd>=3 && (fcntl(fd,F_GETFD)&FD_CLOEXEC) : fd==-1;
    printf("HELPER_RESULT status=%d joined=%d stopped=%d descriptor=%d\n",status,joined,stopped,valid); fflush(stdout);
    if(fd>=0) close(fd);
    free(self);
    return status==0 && joined && stopped && valid ? 0 : 1;
}
