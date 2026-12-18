package main

import (
	"context"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"syscall"
	"time"
)

func main() {
	var configPath string
	if home, ok := os.LookupEnv("HOME"); ok && home != "" {
		configPath = filepath.Join(home, configRelPath)
	}

	res, err := resolveSettings(os.Args, os.LookupEnv, configPath)
	if err != nil {
		fmt.Fprintln(os.Stderr, err.Error())
		var ce *configError
		if errors.As(err, &ce) && ce.showUsage {
			fmt.Fprintln(os.Stderr, formatUsage(os.Args[0]))
		}
		os.Exit(1)
	}

	switch res.kind {
	case resolutionVersion:
		fmt.Println(res.text)
		return
	case resolutionHelp:
		fmt.Fprintln(os.Stderr, res.text)
		return
	}

	cfg := res.config

	// Keep the shared secret out of the environment inherited by osascript.
	_ = os.Unsetenv("PLAYER_TOKEN")

	addr := fmt.Sprintf("%s:%d", cfg.BindAddress, cfg.Port)
	ln, err := net.Listen("tcp4", addr)
	if err != nil {
		fmt.Fprintf(os.Stderr, "listen: %v\n", err)
		os.Exit(1)
	}

	srv := NewServer(cfg, &macOSBackend{}, os.Stdout)
	httpSrv := &http.Server{
		Handler:           srv,
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       5 * time.Second,
	}

	authMode := "off"
	if cfg.Token != "" {
		authMode = "bearer"
	}
	fmt.Printf("Listening on %s auth=%s\n", addr, authMode)

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	go func() {
		<-sigCh
		srv.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(ctx)
	}()

	if err := httpSrv.Serve(ln); err != nil && !errors.Is(err, http.ErrServerClosed) {
		fmt.Fprintf(os.Stderr, "serve: %v\n", err)
		os.Exit(1)
	}
}
