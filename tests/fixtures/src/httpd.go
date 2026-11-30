// A web server as Go programs write them (net/http), and a client
// connection (net.Dial): what a server on MyOS needs of its sockets.
//
//   - It listens on port 8080 and serves "/" and "/quit".
//   - It then tells the test's peer on the host that it is ready: a line
//     over a connection to the port given as its argument (the peer's
//     echo server, 10.0.2.2 with QEMU's user networking), which the peer
//     sends back.
//   - The peer fetches "/" and "/quit" through the port QEMU forwards.
//   - After "/quit" the server shuts down in order and the program exits
//     with 0. Any other end is a failure, with a number saying which.
//
// With "0" as the port there is no peer to tell: whoever started it finds
// the port open, asks what it likes for as long as it likes, and ends it
// with "/quit" (tools/bench measures it so).
//
// With INTERFACES set ("lo=127.0.0.1/8 eth0=10.0.2.15/24") it first looks
// for each among the machine's interfaces (net.Interfaces and their
// addresses: route netlink) and ends with 9 if one is not there.
package main

import (
	"bufio"
	"context"
	"fmt"
	"net"
	"net/http"
	"os"
	"strings"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Println("httpd: needs the peer's port")
		os.Exit(2)
	}
	checkInterfaces()
	listener, err := net.Listen("tcp", ":8080")
	if err != nil {
		fmt.Println("httpd: listen:", err)
		os.Exit(3)
	}
	quit := make(chan struct{})
	served := 0
	mux := http.NewServeMux()
	mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		served++
		fmt.Fprintf(w, "hello from Go on MyOS: %s %s from %s\n", r.Method, r.URL.Path, r.Header.Get("X-Asked-By"))
	})
	mux.HandleFunc("/quit", func(w http.ResponseWriter, r *http.Request) {
		fmt.Fprintf(w, "bye after %d\n", served)
		close(quit)
	})
	server := &http.Server{Handler: mux}
	go server.Serve(listener)

	if os.Args[1] == "0" {
		<-quit
	} else {
		// Ready: say so to the peer, and hear it back.
		conn, err := net.DialTimeout("tcp", "10.0.2.2:"+os.Args[1], 10*time.Second)
		if err != nil {
			fmt.Println("httpd: dial:", err)
			os.Exit(4)
		}
		fmt.Fprintf(conn, "http-ready go\n")
		line, err := bufio.NewReader(conn).ReadString('\n')
		if err != nil || line != "http-ready go\n" {
			fmt.Println("httpd: the peer answered", line, err)
			os.Exit(5)
		}
		conn.Close()

		select {
		case <-quit:
		case <-time.After(60 * time.Second):
			fmt.Println("httpd: nobody asked for /quit")
			os.Exit(6)
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := server.Shutdown(ctx); err != nil {
		fmt.Println("httpd: shutdown:", err)
		os.Exit(7)
	}
	fmt.Printf("httpd: served %d, done\n", served)
}

// The interfaces INTERFACES names, each found with its address.
func checkInterfaces() {
	want := os.Getenv("INTERFACES")
	if want == "" {
		return
	}
	found := map[string]bool{}
	ifs, err := net.Interfaces()
	if err != nil {
		fmt.Println("interfaces:", err)
		os.Exit(9)
	}
	for _, ifi := range ifs {
		addrs, err := ifi.Addrs()
		if err != nil {
			fmt.Println("interfaces:", ifi.Name, err)
			os.Exit(9)
		}
		for _, a := range addrs {
			fmt.Printf("interface: %s %d %v %s\n", ifi.Name, ifi.Index, ifi.Flags, a)
			found[ifi.Name+"="+a.String()] = true
		}
	}
	if all, err := net.InterfaceAddrs(); err != nil || len(all) == 0 {
		fmt.Println("interface addresses:", len(all), err)
		os.Exit(9)
	}
	for _, w := range strings.Fields(want) {
		if !found[w] {
			fmt.Println("interfaces: not found:", w)
			os.Exit(9)
		}
	}
	fmt.Println("interfaces: all found")
}
