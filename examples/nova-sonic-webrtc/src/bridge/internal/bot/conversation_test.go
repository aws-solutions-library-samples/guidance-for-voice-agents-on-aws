package bot

import (
	"context"
	"io"
	"log/slog"
	"testing"
	"time"

	"ivsnovasonic/bridge/internal/audio"
	"ivsnovasonic/bridge/internal/nova"
)

type nopSink struct{}

func (nopSink) PushBuffer([]byte, int, int64) error { return nil }

// testController returns a controller with no Stage or Bedrock client behind
// it: opening a Nova Sonic session always succeeds (with a nil session), and
// refreshes counts strategy refreshes.
func testController() (c *controller, refreshes *int) {
	n := 0
	b := &Bot{
		log:     slog.New(slog.NewTextHandler(io.Discard, nil)),
		strat:   &strategy{},
		playout: audio.NewPlayout(nopSink{}, nova.SampleRate),
		ctrl:    make(chan ctrlMsg, 16),
		stop:    make(chan struct{}),
		ctx:     context.Background(),
	}
	c = &controller{
		b:               b,
		known:           map[string]bool{},
		dial:            func(*conversation) (*nova.Session, error) { return nil, nil },
		refreshStrategy: func() error { n++; return nil },
	}
	return c, &n
}

func (c *controller) send(m ctrlMsg) {
	c.handle(m)
	c.startNext()
}

// novaEnded ends the active conversation as Nova Sonic would after a healthy
// run, for example at the session limit.
func (c *controller) novaEnded(reason string) *conversation {
	conv := c.active
	conv.startedAt = time.Now().Add(-time.Minute)
	c.send(ctrlMsg{kind: msgNovaEnded, conv: conv, reason: reason})
	return conv
}

// A same-user restart must not unsubscribe and resubscribe: the SDK applies
// strategy refreshes asynchronously and can drop the resubscribe.
func TestSameUserRestartKeepsSubscription(t *testing.T) {
	c, refreshes := testController()
	c.send(ctrlMsg{kind: msgSeen, participantID: "u1"})
	if c.active == nil || c.active.userID != "u1" || !c.b.strat.isActive("u1") || *refreshes != 1 {
		t.Fatalf("first conversation not started: active=%v refreshes=%d", c.active, *refreshes)
	}

	for _, reason := range []string{"session_limit", "idle_timeout"} {
		old := c.novaEnded(reason)
		if c.active == nil || c.active == old || c.active.userID != "u1" {
			t.Fatalf("%s: no fresh conversation with u1: active=%v", reason, c.active)
		}
		if !c.b.strat.isActive("u1") {
			t.Errorf("%s: no longer subscribed to u1", reason)
		}
		if *refreshes != 1 {
			t.Errorf("%s: %d strategy refreshes, want 1 (the subscription should be kept)", reason, *refreshes)
		}
	}
}

// With another user waiting, the bot moves on to them and switches its
// subscription.
func TestRestartWithOthersWaitingSwitchesUser(t *testing.T) {
	c, refreshes := testController()
	c.send(ctrlMsg{kind: msgSeen, participantID: "u1"})
	c.send(ctrlMsg{kind: msgSeen, participantID: "u2"})
	c.novaEnded("session_limit")

	if c.active == nil || c.active.userID != "u2" {
		t.Fatalf("expected a conversation with u2, got %v", c.active)
	}
	if c.b.strat.isActive("u1") || !c.b.strat.isActive("u2") {
		t.Error("subscription did not move from u1 to u2")
	}
	if *refreshes != 3 { // subscribe u1, unsubscribe u1, subscribe u2
		t.Errorf("%d strategy refreshes, want 3", *refreshes)
	}
}

// A user kept subscribed between sessions who then leaves is unsubscribed.
func TestUserLeavingBetweenSessionsIsUnsubscribed(t *testing.T) {
	c, refreshes := testController()
	c.send(ctrlMsg{kind: msgSeen, participantID: "u1"})
	conv := c.active
	// Ending early makes the controller back off, so no new session starts yet.
	c.send(ctrlMsg{kind: msgNovaEnded, conv: conv, reason: "stream_error"})
	if c.active != nil || !c.b.strat.isActive("u1") {
		t.Fatalf("expected no conversation but a kept subscription: active=%v", c.active)
	}

	c.send(ctrlMsg{kind: msgLeft, participantID: "u1"})
	if c.b.strat.isActive("u1") {
		t.Error("still subscribed to a user who left")
	}
	if *refreshes != 2 {
		t.Errorf("%d strategy refreshes, want 2", *refreshes)
	}
}
