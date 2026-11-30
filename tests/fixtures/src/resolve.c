/* A name looked up as programs do it: getaddrinfo, with the C library's
 * own resolver (it reads /etc/resolv.conf and asks the name server there
 * over UDP). Built against glibc (dynamic) and musl (static): the two do
 * it with different calls.
 *
 *   resolve NAME [4]
 *
 * prints "resolve: NAME is A.B.C.D" for each IPv4 address found, and
 * exits with 0; with 2 and the library's words for it if there is none.
 * With "4" it asks for IPv4 addresses only (one question); without, for
 * both kinds (two questions, which glibc sends in one call).
 */
#include <arpa/inet.h>
#include <netdb.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: resolve NAME [4]\n");
        return 1;
    }
    struct addrinfo hints;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = (argc > 2 && strcmp(argv[2], "4") == 0) ? AF_INET : AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    struct addrinfo *found = NULL;
    int rc = getaddrinfo(argv[1], NULL, &hints, &found);
    if (rc != 0) {
        printf("resolve: %s: %s\n", argv[1], gai_strerror(rc));
        return 2;
    }
    int shown = 0;
    for (struct addrinfo *p = found; p != NULL; p = p->ai_next) {
        if (p->ai_family != AF_INET) continue;
        char text[INET_ADDRSTRLEN];
        struct sockaddr_in *in = (struct sockaddr_in *)p->ai_addr;
        if (inet_ntop(AF_INET, &in->sin_addr, text, sizeof text) == NULL) continue;
        printf("resolve: %s is %s\n", argv[1], text);
        shown++;
    }
    freeaddrinfo(found);
    return shown != 0 ? 0 : 2;
}
