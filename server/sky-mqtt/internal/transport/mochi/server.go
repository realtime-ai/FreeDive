package mochi

import (
	"context"
	"crypto/tls"
	"fmt"
	"log/slog"
	"sync"

	mqtt "github.com/mochi-mqtt/server/v2"
	"github.com/mochi-mqtt/server/v2/listeners"
	"github.com/mochi-mqtt/server/v2/packets"

	"github.com/realtime-ai/OhMyDive/server/sky-mqtt/internal/transport"
)

// Config configures the embedded Mochi-MQTT v5 gateway broker.
type Config struct {
	TCPAddr   string // e.g. ":1883" or "127.0.0.1:0" for ephemeral test port
	WSAddr    string // optional e.g. ":8083"; empty disables WebSocket listener
	TLSConfig *tls.Config
	TokenAuth TokenValidator
	Logger    *slog.Logger
}

// Broker wraps mochi-mqtt/server/v2 and implements transport.TransportAdapter.
type Broker struct {
	cfg      Config
	server   *mqtt.Server
	tcp      *listeners.TCP
	ws       *listeners.Websocket
	inlineCl *mqtt.Client
	handler  transport.IngressHandler

	mu      sync.Mutex
	started bool
}

func NewBroker(cfg Config, handler transport.IngressHandler) (*Broker, error) {
	if cfg.TCPAddr == "" {
		cfg.TCPAddr = "127.0.0.1:1883"
	}
	logger := cfg.Logger
	if logger == nil {
		logger = slog.Default()
	}

	opts := &mqtt.Options{
		InlineClient:             true,
		Logger:                   logger,
		ClientNetReadBufferSize:  64 * 1024,
		ClientNetWriteBufferSize: 64 * 1024,
	}
	srv := mqtt.New(opts)
	// Allow generous Topic Alias and packet sizes for screen Keyframes (up to 4 MiB).
	srv.Options.Capabilities.MaximumPacketSize = 4 * 1024 * 1024
	srv.Options.Capabilities.TopicAliasMaximum = 64

	if err := srv.AddHook(NewAuthHook(cfg.TokenAuth), nil); err != nil {
		return nil, fmt.Errorf("add auth hook: %w", err)
	}
	if err := srv.AddHook(NewIngressHook(handler), nil); err != nil {
		return nil, fmt.Errorf("add ingress hook: %w", err)
	}

	tcp := listeners.NewTCP(listeners.Config{
		ID:        "sky-tcp",
		Address:   cfg.TCPAddr,
		TLSConfig: cfg.TLSConfig,
	})
	if err := srv.AddListener(tcp); err != nil {
		return nil, fmt.Errorf("add tcp listener: %w", err)
	}

	var ws *listeners.Websocket
	if cfg.WSAddr != "" {
		ws = listeners.NewWebsocket(listeners.Config{
			ID:        "sky-ws",
			Address:   cfg.WSAddr,
			TLSConfig: cfg.TLSConfig,
		})
		if err := srv.AddListener(ws); err != nil {
			return nil, fmt.Errorf("add ws listener: %w", err)
		}
	}

	inlineCl := srv.NewClient(nil, "local", "sky-gateway-inline", true)
	return &Broker{
		cfg:      cfg,
		server:   srv,
		tcp:      tcp,
		ws:       ws,
		inlineCl: inlineCl,
		handler:  handler,
	}, nil
}

func (b *Broker) Start(_ context.Context) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.started {
		return nil
	}
	if err := b.server.Serve(); err != nil {
		return err
	}
	b.started = true
	return nil
}

func (b *Broker) Close() error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if !b.started {
		return nil
	}
	b.started = false
	return b.server.Close()
}

// TCPAddr returns the actual bound TCP address (especially useful when configured with ":0").
func (b *Broker) TCPAddr() string {
	if b.tcp != nil {
		return b.tcp.Address()
	}
	return b.cfg.TCPAddr
}

// Publish injects an MQTT v5 publish packet directly into the embedded broker with full v5 properties.
func (b *Broker) Publish(_ context.Context, topic string, payload []byte, opts transport.PublishOptions) error {
	props := packets.Properties{
		ContentType:           opts.ContentType,
		ResponseTopic:         opts.ResponseTopic,
		MessageExpiryInterval: opts.MessageExpiry,
	}
	if opts.CorrelationID != "" {
		props.CorrelationData = []byte(opts.CorrelationID)
	}
	pk := packets.Packet{
		FixedHeader: packets.FixedHeader{
			Type:   packets.Publish,
			Qos:    opts.QoS,
			Retain: opts.Retain,
		},
		TopicName:  topic,
		Payload:    payload,
		PacketID:   uint16(opts.QoS), // Mochi requires non-zero PacketID when QoS > 0.
		Properties: props,
	}
	return b.server.InjectPacket(b.inlineCl, pk)
}
