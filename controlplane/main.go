package main

import (
	"log"
	"net/http"
	"os"

	"github.com/nginx-plus-oss/npo/controlplane/api"
)

func main() {
	port := os.Getenv("NPO_API_PORT")
	if port == "" {
		port = "8080"
	}

	internalURL := os.Getenv("NPO_INTERNAL_URL")
	if internalURL == "" {
		internalURL = "http://127.0.0.1:9191"
	}

	bridge := api.NewBridge(internalURL)
	router := api.NewRouter(bridge)

	log.Printf("[npo-controlplane] starting on :%s (internal: %s)", port, internalURL)

	if err := http.ListenAndServe(":"+port, router); err != nil {
		log.Fatalf("[npo-controlplane] failed to start: %v", err)
	}
}
