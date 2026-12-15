# --- Serve with nginx ---
FROM nginx:1.31-alpine-perl@sha256:772c22f4594db4bffb957f6889eef215c4bde87b14cbc251f240a43641bfe903

COPY ./www /usr/share/nginx/html

EXPOSE 80
CMD ["nginx", "-g", "daemon off;"]
