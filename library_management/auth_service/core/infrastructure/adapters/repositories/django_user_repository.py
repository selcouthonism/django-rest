from core.domain.entities.login_credential import LoginCredential
from core.domain.interfaces.repositories.user_repository import IUserRepository
from django_app.models import LoginCredentialModel, UserRoleModel

class DjangoUserRepository(IUserRepository):
    def get_by_username(self, username: str) -> LoginCredential | None:
        return self._get_login_credential(username=username)
        
    def get_by_id(self, user_id: int) -> LoginCredential | None:
        return self._get_login_credential(user_id=user_id)


    def _get_login_credential(self, 
                              *, 
                              username: str | None = None, 
                              user_id: int | None = None
    ) -> LoginCredential | None:

        if (username is None) == (user_id is None):
            raise ValueError("Provide exactly one of username or user_id")

        try:
            if username is not None:
                db_user = LoginCredentialModel.objects.only(
                    "user_id",
                    "username",
                    "password_hash"
                ).get(username=username)

            else:
                db_user = LoginCredentialModel.objects.only(
                    "user_id",
                    "username",
                    "password_hash"
                ).get(user_id=user_id)

        except LoginCredentialModel.DoesNotExist:
            return None

        # Retrieve roles associated with this user.
        roles = list(
            UserRoleModel.objects
            .filter(user_id=db_user.user_id)
            .order_by("role__role_name")
            .values_list("role__role_name", flat=True)
        )

        # Convert ORM model into a domain entity.
        return LoginCredential(
            user_id=db_user.user_id,
            username=db_user.username,
            password_hash=db_user.password_hash,
            roles=roles
        )
