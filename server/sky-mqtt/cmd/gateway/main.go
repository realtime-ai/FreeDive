package main

import (
	"context"
	"encoding/json"
	"flag"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"strings"
	"syscall"
	"time"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/protocol"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/session"
	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/transport/mochi"
)

func main() {
	var (
		tcpAddr  = flag.String("tcp", ":1883", "MQTT v5 TCP listen address")
		wsAddr   = flag.String("ws", ":8083", "MQTT v5 WebSocket listen address (empty to disable)")
		httpAddr = flag.String("http", ":8090", "HTTP observability & control API listen address")
		token    = flag.String("token", "", "Shared bearer token required in MQTT password (empty = open dev mode)")
		logLevel = flag.String("log-level", "info", "Log level: debug | info | warn | error")
	)
	flag.Parse()

	lvl := new(slog.LevelVar)
	switch strings.ToLower(*logLevel) {
	case "debug":
		lvl.Set(slog.LevelDebug)
	case "warn":
		lvl.Set(slog.LevelWarn)
	case "error":
		lvl.Set(slog.LevelError)
	default:
		lvl.Set(slog.LevelInfo)
	}
	logger := slog.New(slog.NewTextHandler(os.Stdout, &slog.HandlerOptions{Level: lvl}))

	mgr := session.NewManager(logger, nil, func(ev session.ScreenFrameEvent) {
		logger.Debug("screen reconstructed",
			"session_id", ev.SessionID,
			"frame_id", ev.Meta.FrameID,
			"type", ev.Meta.FrameType,
			"rects", ev.Meta.RectCount,
			"wire_bytes", ev.Meta.WireBytes,
		)
	})

	broker, err := mochi.NewBroker(mochi.Config{
		TCPAddr:   *tcpAddr,
		WSAddr:    *wsAddr,
		TokenAuth: mochi.StaticTokenValidator(*token),
		Logger:    logger,
	}, mgr)
	if err != nil {
		logger.Error("failed to initialize mochi broker", "err", err)
		os.Exit(1)
	}
	mgr.AttachTransport(broker)

	ctx, cancel := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer cancel()

	if err := broker.Start(ctx); err != nil {
		logger.Error("failed to start mqtt broker", "err", err)
		os.Exit(1)
	}
	defer func() {
		mgr.CloseAll()
		_ = broker.Close()
	}()

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok\n"))
	})
	mux.HandleFunc("GET /stats", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"tcp_addr": broker.TCPAddr(),
			"sessions": mgr.Snapshots(),
		})
	})
	mux.HandleFunc("GET /sessions/{id}/aligned", func(w http.ResponseWriter, r *http.Request) {
		id := r.PathValue("id")
		s, ok := mgr.Get(id)
		if !ok {
			http.Error(w, "session not found", http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(s.AlignedContext())
	})
	mux.HandleFunc("GET /sessions/{id}/snapshot.jpg", func(w http.ResponseWriter, r *http.Request) {
		id := r.PathValue("id")
		s, ok := mgr.Get(id)
		if !ok {
			http.Error(w, "session not found", http.StatusNotFound)
			return
		}
		jpg, _, err := s.Screen.SnapshotJPEG(75)
		if err != nil {
			http.Error(w, err.Error(), http.StatusNotFound)
			return
		}
		w.Header().Set("Content-Type", "image/jpeg")
		_, _ = w.Write(jpg)
	})
	mux.HandleFunc("POST /sessions/{id}/keyframe", func(w http.ResponseWriter, r *http.Request) {
		id := r.PathValue("id")
		s, ok := mgr.Get(id)
		if !ok {
			http.Error(w, "session not found", http.StatusNotFound)
			return
		}
		if err := s.SendRequestKeyframe(r.Context(), "http_demand", 0, true); err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.WriteHeader(http.StatusAccepted)
	})
	mux.HandleFunc("POST /sessions/{id}/ctrl", func(w http.ResponseWriter, r *http.Request) {
		id := r.PathValue("id")
		s, ok := mgr.Get(id)
		if !ok {
			http.Error(w, "session not found", http.StatusNotFound)
			return
		}
		var req struct {
			Type         protocol.ControlType   `json:"type"`
			AckMode      protocol.AckMode       `json:"ack_mode"`
			Precondition *protocol.Precondition `json:"precondition,omitempty"`
			Payload      json.RawMessage        `json:"payload,omitempty"`
		}
		if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
			http.Error(w, err.Error(), http.StatusBadRequest)
			return
		}
		if req.AckMode == "" {
			req.AckMode = protocol.AckModeExec
		}
		callCtx, callCancel := context.WithTimeout(r.Context(), 5*time.Second)
		defer callCancel()
		ack, err := s.SendControl(callCtx, req.Type, req.AckMode, req.Precondition, req.Payload)
		if err != nil {
			http.Error(w, err.Error(), http.StatusGatewayTimeout)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(ack)
	})

	httpSrv := &http.Server{Addr: *httpAddr, Handler: mux}
	go func() {
		logger.Info("sky-mqtt gateway started",
			"mqtt_tcp", broker.TCPAddr(),
			"mqtt_ws", *wsAddr,
			"http_api", *httpAddr,
		)
		if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			logger.Error("http server error", "err", err)
		}
	}()

	<-ctx.Done()
	logger.Info("shutting down sky-mqtt gateway")
	shutCtx, shutCancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer shutCancel()
	_ = httpSrv.Shutdown(shutCtx)
}
