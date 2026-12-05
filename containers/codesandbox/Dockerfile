# --- Serve with nginx ---
FROM nginx:1.31-alpine-perl@sha256:657ad086276f94adb66bfd17d26331abc2170adc68c8feec852ba6e7e85ce60d

COPY ./www /usr/share/nginx/html

EXPOSE 80
CMD ["nginx", "-g", "daemon off;"]
