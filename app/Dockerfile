FROM golang:1.26-alpine AS build
WORKDIR /app
COPY go.mod main.go ./
RUN CGO_ENABLED=0 go build -o /iac-app .

FROM scratch
COPY --from=build /iac-app /iac-app
USER 10001:10001
EXPOSE 8080
ENTRYPOINT ["/iac-app"]
