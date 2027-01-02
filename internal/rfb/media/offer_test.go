package media

import "testing"

func TestOfferClampsField9BitrateTiersToMaximumBitrate(t *testing.T) {
	tests := []struct {
		name       string
		maxBitrate int64
		wantMax    uint64
		want20M    uint64
		want6M     uint64
	}{
		{
			name:       "custom 35 Mbps gaming cap clamps 100M/75M/40M tiers",
			maxBitrate: 35_000_000,
			wantMax:    35_000_000,
			want20M:    20_000_000,
			want6M:     6_000_000,
		},
		{
			name:       "default 60 Mbps clamps 100M/75M tiers to 60M",
			maxBitrate: 0,
			wantMax:    defaultVideoBitrate,
			want20M:    20_000_000,
			want6M:     6_000_000,
		},
		{
			name:       "explicit 75 Mbps preserves 75M tier and clamps 100M to 75M",
			maxBitrate: 75_000_000,
			wantMax:    75_000_000,
			want20M:    20_000_000,
			want6M:     6_000_000,
		},
		{
			name:       "explicit 100 Mbps LAN cap preserves 100M tier without clamping to 60M",
			maxBitrate: 100_000_000,
			wantMax:    100_000_000,
			want20M:    20_000_000,
			want6M:     6_000_000,
		},
		{
			name:       "low 10 Mbps cap clamps 20M/40M/75M/100M tiers",
			maxBitrate: 10_000_000,
			wantMax:    10_000_000,
			want20M:    10_000_000,
			want6M:     6_000_000,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			offer, err := NewOffer(OfferOptions{
				Codecs:         []Codec{CodecHEVC},
				TilesPerFrame:  4,
				VideoMode:      VideoModeRemoteDesktop,
				MaximumBitrate: tc.maxBitrate,
			})
			if err != nil {
				t.Fatalf("NewOffer failed: %v", err)
			}
			msg, err := parseProto(offer.videoBlob(1))
			if err != nil {
				t.Fatalf("parseProto(videoBlob) failed: %v", err)
			}
			tiers := make(map[uint64]uint64)
			for _, entry := range msg.messages(9) {
				kind, _ := entry.uint(1)
				rate, _ := entry.uint(2)
				flags, _ := entry.uint(3)
				if kind == 0 && flags != 0 {
					tiers[flags] = rate
					if rate > tc.wantMax {
						t.Errorf("field-9 tier flags=%d bitrate=%d exceeds cap %d", flags, rate, tc.wantMax)
					}
				}
			}
			for _, flags := range []uint64{1048576, 262144} {
				if got := tiers[flags]; got != tc.wantMax {
					t.Errorf("tier %d = %d, want %d", flags, got, tc.wantMax)
				}
			}
			want75M := min(uint64(75_000_000), tc.wantMax)
			if got := tiers[524288]; got != want75M {
				t.Errorf("tier 524288 = %d, want %d", got, want75M)
			}
			if got := tiers[98304]; got != tc.want20M {
				t.Errorf("tier 98304 = %d, want %d", got, tc.want20M)
			}
			if got := tiers[131072]; got != tc.want6M {
				t.Errorf("tier 131072 = %d, want %d", got, tc.want6M)
			}

			// Audio blob must not clamp fixed native AVConference field-9 tiers.
			audioMsg, err := parseProto(offer.audioBlob(1))
			if err != nil {
				t.Fatalf("parseProto(audioBlob) failed: %v", err)
			}
			audioTiers := make(map[uint64]uint64)
			for _, entry := range audioMsg.messages(9) {
				kind, _ := entry.uint(1)
				rate, _ := entry.uint(2)
				flags, _ := entry.uint(3)
				if kind == 0 && flags != 0 {
					audioTiers[flags] = rate
				}
			}
			for flags, want := range map[uint64]uint64{
				98304:   20_000_000,
				12288:   40_000_000,
				1048576: 100_000_000,
				131072:  6_000_000,
				524288:  75_000_000,
			} {
				if got := audioTiers[flags]; got != want {
					t.Errorf("audioBlob field-9 tier %d = %d, want unclamped native %d", flags, got, want)
				}
			}
		})
	}

	if _, err := NewOffer(OfferOptions{
		Codecs:         []Codec{CodecHEVC},
		MaximumBitrate: maximumVideoBitrate + 1,
	}); err == nil {
		t.Fatalf("expected NewOffer to reject bitrate above %d", maximumVideoBitrate)
	}
}
