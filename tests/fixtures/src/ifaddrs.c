/* The machine's interfaces as programs ask for them: getifaddrs (route
 * netlink's dumps of links and addresses, read by the C library) and
 * if_nameindex. Built against glibc (dynamic) and musl (static): each
 * library asks and reads the answers in its own way.
 *
 *   ifaddrs [NAME=A.B.C.D/PREFIX | NAME=up | NAME=packet | NAME#INDEX]...
 *
 * prints a line for each entry found and exits with 0 if every
 * expectation given was met: an IPv4 address with its netmask, an
 * interface that is up and running, a link-level (AF_PACKET) entry, an
 * interface's number (from if_nameindex, if_nametoindex and
 * if_indextoname). Exits with 2 (and says which) otherwise.
 */
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>

#ifndef AF_PACKET
#define AF_PACKET 17
#endif

static int prefix_of(const struct sockaddr *mask) {
    if (mask == NULL) return -1;
    unsigned int m = ntohl(((const struct sockaddr_in *)mask)->sin_addr.s_addr);
    int n = 0;
    while (m & 0x80000000u) {
        n++;
        m <<= 1;
    }
    return n;
}

int main(int argc, char **argv) {
    struct ifaddrs *list = NULL;
    if (getifaddrs(&list) != 0) {
        perror("ifaddrs: getifaddrs");
        return 1;
    }
    for (struct ifaddrs *a = list; a != NULL; a = a->ifa_next) {
        int family = a->ifa_addr ? a->ifa_addr->sa_family : -1;
        if (family == AF_INET) {
            char text[INET_ADDRSTRLEN];
            inet_ntop(AF_INET, &((struct sockaddr_in *)a->ifa_addr)->sin_addr, text, sizeof text);
            printf("ifaddrs: %s inet %s/%d flags 0x%x\n", a->ifa_name, text, prefix_of(a->ifa_netmask), a->ifa_flags);
        } else {
            printf("ifaddrs: %s family %d flags 0x%x\n", a->ifa_name, family, a->ifa_flags);
        }
    }
    struct if_nameindex *names = if_nameindex();
    if (names == NULL) {
        perror("ifaddrs: if_nameindex");
        freeifaddrs(list);
        return 1;
    }
    for (struct if_nameindex *n = names; n->if_index != 0; n++) printf("ifaddrs: %s is %u\n", n->if_name, n->if_index);

    int failed = 0;
    for (int i = 1; i < argc; i++) {
        char name[64];
        const char *want = argv[i];
        const char *eq = strpbrk(want, "=#");
        if (eq == NULL || (size_t)(eq - want) >= sizeof name) {
            fprintf(stderr, "ifaddrs: what is %s?\n", want);
            return 1;
        }
        memcpy(name, want, (size_t)(eq - want));
        name[eq - want] = '\0';
        const char *what = eq + 1;
        int met = 0;
        if (*eq == '#') {
            /* Listed with its number (netlink), and the number and the
             * name of each other (ioctl). */
            unsigned index = (unsigned)atoi(what);
            char back[IF_NAMESIZE];
            for (struct if_nameindex *n = names; n->if_index != 0; n++)
                if (strcmp(n->if_name, name) == 0 && n->if_index == index) met = 1;
            if (if_nametoindex(name) != index) met = 0;
            if (if_indextoname(index, back) == NULL || strcmp(back, name) != 0) met = 0;
        } else {
            for (struct ifaddrs *a = list; a != NULL; a = a->ifa_next) {
                if (strcmp(a->ifa_name, name) != 0 || a->ifa_addr == NULL) continue;
                int family = a->ifa_addr->sa_family;
                if (strcmp(what, "up") == 0) {
                    if ((a->ifa_flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)) met = 1;
                } else if (strcmp(what, "packet") == 0) {
                    if (family == AF_PACKET) met = 1;
                } else if (family == AF_INET) {
                    char text[INET_ADDRSTRLEN + 8];
                    inet_ntop(AF_INET, &((struct sockaddr_in *)a->ifa_addr)->sin_addr, text, INET_ADDRSTRLEN);
                    snprintf(text + strlen(text), 8, "/%d", prefix_of(a->ifa_netmask));
                    if (strcmp(text, what) == 0) met = 1;
                }
            }
        }
        if (!met) {
            printf("ifaddrs: not found: %s\n", want);
            failed = 1;
        }
    }
    if_freenameindex(names);
    freeifaddrs(list);
    return failed ? 2 : 0;
}
