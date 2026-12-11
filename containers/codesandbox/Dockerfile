# --- Serve with nginx ---
FROM nginx:1.31-alpine-perl@sha256:47f4fa466f77d4714afe2c87d2281a2e453576dfb7b580516a3b79b3fc630602

COPY ./www /usr/share/nginx/html

EXPOSE 80
CMD ["nginx", "-g", "daemon off;"]
